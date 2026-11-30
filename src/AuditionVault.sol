// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {AuditionHook} from "./AuditionHook.sol";
import {GhostMath} from "./libraries/GhostMath.sol";
import {Settlement} from "./libraries/Settlement.sol";

/// @notice What the vault needs from the bond manager (its governor) at settlement.
interface IBondManager {
    function feeWad() external view returns (uint256);
    function slash(uint256 shortfall, uint256 aum) external returns (uint256 paid);
    /// The vault size (token1 value) the current manager's bond covers; deposits beyond it are refused.
    function capacity() external view returns (uint256);
}

/// @title AuditionVault
/// @notice Holds depositors' money in the Audition pool and lets the current manager move it, within guardrails.
///
/// Holdings: a full-range base layer (so every price move pays fees), the manager's range, and idle tokens.
/// - Deposits and withdrawals are in kind and pro rata to everything the vault holds, after first collecting
///   earned fees. No price is used, so a deposit or withdrawal can't be mispriced by moving the pool.
/// - The manager never holds funds. It can only call `rebalance(lower, upper)`, which moves the managed part of
///   the vault to a new range without swapping: the old range is withdrawn, the base layer is trimmed to its
///   target share, everything else goes into the new range, and whatever doesn't fit stays idle. Guardrails: the
///   range must contain the TWAP, be at least `MIN_WIDTH` wide and sit on valid ticks; at most
///   `MAX_REBALANCES_PER_DAY`; and the migration guard requires |spot - TWAP| <= `MAX_TWAP_DEVIATION`, so a price
///   pushed inside one block can't trigger a move.
///
/// Settlement (`settle`, anyone, once per `PERIOD`): the vault's return is the change in net asset value per
/// share at the TWAP since the last settlement (so deposits and withdrawals don't distort it). The benchmark is a
/// passive full-range position over the same interval. Excess = (vault - benchmark) x NAV at the start. A positive
/// excess pays the manager phi of it, as new shares, only for gains above the high-water mark. A shortfall beyond
/// the tolerance band is slashed from the manager's bond into the vault.
contract AuditionVault is ERC20, IUnlockCallback, ReentrancyGuard {
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;
    using CurrencySettler for Currency;

    error NotPoolManager();
    error NotManager();
    error NotGovernor();
    error ZeroAmount();
    error SlippageExceeded();
    error FirstDepositTooSmall();
    error RangeTooNarrow();
    error RangeOffSpacing();
    error RangeExcludesTwap(int24 twapTick);
    error PriceAwayFromTwap(int24 spotTick, int24 twapTick);
    error TooManyRebalances();
    error SettlementTooEarly();
    error OverCapacity(uint256 nav, uint256 capacity);

    enum Action {
        Deposit,
        Withdraw,
        Rebalance,
        Collect
    }

    struct SettlementPoint {
        uint256 navPerShareWad;
        uint256 nav;
        uint256 feeGrowth0X128;
        uint256 feeGrowth1X128;
        int24 tick;
        uint64 time;
    }

    IPoolManager public immutable poolManager;
    AuditionHook public immutable hook;
    address public immutable governor; // appoints the manager (the bond manager, once it exists)

    uint256 public immutable BASE_BPS; // share of value kept in the full-range base layer after a rebalance
    int24 public immutable MIN_WIDTH;
    int24 public immutable MAX_TWAP_DEVIATION;
    uint32 public immutable TWAP_WINDOW;
    uint256 public immutable MAX_REBALANCES_PER_DAY;
    uint32 public immutable PERIOD;

    uint256 public constant DEAD_SHARES = 1000;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    bytes32 public constant BASE_SALT = bytes32(0);
    bytes32 public constant MANAGED_SALT = bytes32(uint256(1));

    address public manager;
    int24 public managedLower;
    int24 public managedUpper;
    mapping(uint256 day => uint256) public rebalancesOnDay;

    SettlementPoint public lastSettlement;
    uint256 public highWaterMarkWad;
    /// The current manager's running lead over the benchmark since appointment (sum of per-period excess
    /// returns, with slashes credited back), and its highest value so far. Fees are paid only on new highs, so a
    /// manager is never paid twice for the same outperformance, or for luck that a later losing period gives back.
    int256 public cumulativeExcessWad;
    int256 public excessMarkWad;

    event Deposited(address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdrawn(address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalanced(address indexed manager, int24 tickLower, int24 tickUpper, int24 twapTick);
    event ManagerSet(address indexed manager);
    event Settled(
        address indexed manager,
        int256 vaultReturnWad,
        int256 benchmarkReturnWad,
        int256 excess,
        uint256 fee,
        uint256 slashed
    );

    struct Config {
        uint256 baseBps;
        int24 minWidth;
        int24 maxTwapDeviation;
        uint32 twapWindow;
        uint256 maxRebalancesPerDay;
        uint32 period; // settlement period in seconds
    }

    constructor(AuditionHook _hook, address _governor, Config memory c) ERC20("Audition Vault Share", "AUDV") {
        hook = _hook;
        poolManager = _hook.poolManager();
        governor = _governor;
        BASE_BPS = c.baseBps;
        MIN_WIDTH = c.minWidth;
        MAX_TWAP_DEVIATION = c.maxTwapDeviation;
        TWAP_WINDOW = c.twapWindow;
        MAX_REBALANCES_PER_DAY = c.maxRebalancesPerDay;
        PERIOD = c.period;
    }

    // ---------------------------------------------------------------
    // Depositors
    // ---------------------------------------------------------------

    /// @notice Deposit up to `max0` / `max1`, in proportion to the vault's holdings. Returns shares minted.
    /// The first deposit goes entirely into the full-range base layer.
    function deposit(uint256 max0, uint256 max1, uint256 minShares) external nonReentrant returns (uint256 shares) {
        if (max0 == 0 && max1 == 0) revert ZeroAmount();
        uint256 paid0;
        uint256 paid1;
        (shares, paid0, paid1) = abi.decode(
            poolManager.unlock(abi.encode(Action.Deposit, abi.encode(msg.sender, max0, max1))),
            (uint256, uint256, uint256)
        );
        if (shares < minShares || paid0 > max0 || paid1 > max1) revert SlippageExceeded();
        if (totalSupply() == 0) {
            if (shares <= DEAD_SHARES) revert FirstDepositTooSmall();
            _mint(DEAD, DEAD_SHARES);
            shares -= DEAD_SHARES;
        }
        _mint(msg.sender, shares);
        if (manager != address(0)) {
            // Capacity: a bond covers a vault of a given size; growing past it would leave depositors under-insured.
            uint256 nav = navAt(hook.twapTick(TWAP_WINDOW));
            uint256 cap = IBondManager(governor).capacity();
            if (nav > cap) revert OverCapacity(nav, cap);
        }
        emit Deposited(msg.sender, shares, paid0, paid1);
    }

    /// @notice Burn `shares` for the same fraction of every holding.
    function withdraw(uint256 shares, uint256 min0, uint256 min1)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        _burn(msg.sender, shares);
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(Action.Withdraw, abi.encode(msg.sender, shares, supply))), (uint256, uint256)
        );
        if (amount0 < min0 || amount1 < min1) revert SlippageExceeded();
        emit Withdrawn(msg.sender, shares, amount0, amount1);
    }

    // ---------------------------------------------------------------
    // Manager
    // ---------------------------------------------------------------

    /// @notice Appoint the manager (the bond manager does this when a promoted challenger posts its bond). An
    /// outgoing manager is settled first for its partial period, so being replaced never escapes a fee or a slash.
    /// The new manager's first settlement period starts now.
    function setManager(address _manager) external nonReentrant {
        if (msg.sender != governor) revert NotGovernor();
        if (manager != address(0) && lastSettlement.navPerShareWad > 0 && block.timestamp > lastSettlement.time) {
            _settle(); // nothing to settle if the period started this very block
        }
        manager = _manager;
        (cumulativeExcessWad, excessMarkWad) = (0, 0);
        poolManager.unlock(abi.encode(Action.Collect, ""));
        _startPeriod();
        emit ManagerSet(_manager);
    }

    // ---------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------

    /// @notice Settle the period against the passive full-range benchmark: pay the fee or take the slash.
    function settle() external nonReentrant {
        if (block.timestamp < lastSettlement.time + PERIOD) revert SettlementTooEarly();
        _settle();
    }

    function _settle() private {
        SettlementPoint memory prev = lastSettlement;
        poolManager.unlock(abi.encode(Action.Collect, ""));
        SettlementPoint memory cur = _point();

        int256 vaultReturn;
        int256 benchmarkReturn;
        int256 excess;
        uint256 fee;
        uint256 slashed;
        if (manager != address(0) && prev.navPerShareWad > 0) {
            vaultReturn = int256(Math.mulDiv(cur.navPerShareWad, 1e18, prev.navPerShareWad)) - 1e18;
            unchecked {
                benchmarkReturn = Settlement.benchmarkReturnWad(
                    prev.tick,
                    cur.tick,
                    cur.feeGrowth0X128 - prev.feeGrowth0X128,
                    cur.feeGrowth1X128 - prev.feeGrowth1X128,
                    hook.poolKey().tickSpacing
                );
            }
            excess = (vaultReturn - benchmarkReturn) * int256(prev.nav) / 1e18;
            int256 cumulative = cumulativeExcessWad + (vaultReturn - benchmarkReturn);
            if (excess < 0) {
                slashed = IBondManager(governor).slash(uint256(-excess), prev.nav);
                cumulative += int256(Math.mulDiv(slashed, 1e18, prev.nav)); // depositors were repaid this part
            } else if (cumulative > excessMarkWad && cur.navPerShareWad > highWaterMarkWad) {
                fee = _payFee(cur, prev.nav, uint256(excess), uint256(cumulative - excessMarkWad));
            }
            cumulativeExcessWad = cumulative;
            if (cumulative > excessMarkWad) excessMarkWad = cumulative;
        }
        emit Settled(manager, vaultReturn, benchmarkReturn, excess, fee, slashed);
        _startPeriod();
    }

    /// @dev The fee is phi x the period's excess, limited to the gain above both marks: the share-price high-water
    /// mark and the manager's best cumulative lead over the benchmark.
    function _payFee(SettlementPoint memory cur, uint256 prevNav, uint256 excess, uint256 newLeadWad)
        private
        returns (uint256 fee)
    {
        uint256 aboveMark = Math.mulDiv(cur.navPerShareWad - highWaterMarkWad, totalSupply(), 1e18);
        uint256 aboveLead = Math.mulDiv(newLeadWad, prevNav, 1e18);
        Settlement.Params memory p;
        p.feeWad = IBondManager(governor).feeWad();
        fee = Settlement.feeValue(p, excess, Math.min(aboveMark, aboveLead));
        _mint(manager, Settlement.feeShares(fee, cur.nav, totalSupply()));
    }

    /// @dev Record the starting point of the next period and lift the high-water mark if the share price rose.
    function _startPeriod() private {
        SettlementPoint memory point = _point();
        lastSettlement = point;
        if (point.navPerShareWad > highWaterMarkWad) highWaterMarkWad = point.navPerShareWad;
    }

    function _point() private view returns (SettlementPoint memory point) {
        point.tick = hook.twapTick(TWAP_WINDOW);
        point.nav = navAt(point.tick);
        uint256 supply = totalSupply();
        point.navPerShareWad = supply == 0 ? 0 : Math.mulDiv(point.nav, 1e18, supply);
        (point.feeGrowth0X128, point.feeGrowth1X128) = poolManager.getFeeGrowthGlobals(_poolId());
        point.time = uint64(block.timestamp);
    }

    /// @notice Move the managed part of the vault to [tickLower, tickUpper], inside the guardrails.
    function rebalance(int24 tickLower, int24 tickUpper) external nonReentrant {
        if (msg.sender != manager) revert NotManager();
        int24 spacing = hook.poolKey().tickSpacing;
        if (tickUpper - tickLower < MIN_WIDTH) revert RangeTooNarrow();
        if (tickLower % spacing != 0 || tickUpper % spacing != 0) revert RangeOffSpacing();
        int24 twap = hook.twapTick(TWAP_WINDOW);
        if (twap < tickLower || twap >= tickUpper) revert RangeExcludesTwap(twap);
        (, int24 spot,,) = poolManager.getSlot0(_poolId());
        int24 gap = spot > twap ? spot - twap : twap - spot;
        if (gap > MAX_TWAP_DEVIATION) revert PriceAwayFromTwap(spot, twap);
        uint256 day = block.timestamp / 1 days;
        if (++rebalancesOnDay[day] > MAX_REBALANCES_PER_DAY) revert TooManyRebalances();

        poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(tickLower, tickUpper)));
        (managedLower, managedUpper) = (tickLower, tickUpper);
        emit Rebalanced(msg.sender, tickLower, tickUpper, twap);
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function baseLiquidity() public view returns (uint128) {
        (int24 lower, int24 upper) = _fullRange();
        return _liquidity(lower, upper, BASE_SALT);
    }

    function managedLiquidity() public view returns (uint128) {
        if (managedLower == managedUpper) return 0;
        return _liquidity(managedLower, managedUpper, MANAGED_SALT);
    }

    /// @notice Token amounts the vault holds (positions at the current price, plus idle), excluding uncollected fees.
    function totalAmounts() public view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(_poolId());
        return _totalAmountsAt(sqrtPrice);
    }

    /// @notice Net asset value in token1 with everything valued at the price of `tick` (use a TWAP tick).
    function navAt(int24 tick) public view returns (uint256) {
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(tick);
        (uint256 amount0, uint256 amount1) = _totalAmountsAt(sqrtPrice);
        return GhostMath.valueOfAmounts(amount0, amount1, sqrtPrice);
    }

    // ---------------------------------------------------------------
    // Pool callback
    // ---------------------------------------------------------------

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (Action action, bytes memory args) = abi.decode(data, (Action, bytes));
        if (action == Action.Deposit) return _depositCallback(args);
        if (action == Action.Withdraw) return _withdrawCallback(args);
        if (action == Action.Collect) {
            _collectFees();
            return "";
        }
        _rebalanceCallback(args);
        return "";
    }

    function _depositCallback(bytes memory args) private returns (bytes memory) {
        (address user, uint256 max0, uint256 max1) = abi.decode(args, (address, uint256, uint256));
        _collectFees();
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(_poolId());
        uint256 supply = totalSupply();
        (int24 fullLower, int24 fullUpper) = _fullRange();

        if (supply == 0) {
            uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
                sqrtPrice, TickMath.getSqrtPriceAtTick(fullLower), TickMath.getSqrtPriceAtTick(fullUpper), max0, max1
            );
            (uint256 owed0, uint256 owed1) = _modify(fullLower, fullUpper, BASE_SALT, int256(uint256(liquidity)));
            _payPool(user, owed0, owed1);
            return abi.encode(uint256(liquidity), owed0, owed1);
        }

        return _depositProRata(user, max0, max1, sqrtPrice, supply);
    }

    function _depositProRata(address user, uint256 max0, uint256 max1, uint160 sqrtPrice, uint256 supply)
        private
        returns (bytes memory)
    {
        // Shares for the largest pro-rata slice the user's maximums cover, sized from a little under the maximum
        // so the maximum is a true ceiling (see `_buffer`).
        (uint256 total0, uint256 total1) = _totalAmountsAt(sqrtPrice);
        uint256 shares = type(uint256).max;
        if (total0 > 0) shares = Math.mulDiv(_less(max0, _buffer(max0, total0)), supply, total0);
        if (total1 > 0) shares = Math.min(shares, Math.mulDiv(_less(max1, _buffer(max1, total1)), supply, total1));
        if (shares == 0 || shares == type(uint256).max) revert ZeroAmount();

        // Idle tokens first (read before any position changes), rounded up in the vault's favour.
        uint256 idle0 = Math.mulDiv(_balance(0), shares, supply, Math.Rounding.Ceil);
        uint256 idle1 = Math.mulDiv(_balance(1), shares, supply, Math.Rounding.Ceil);

        // Then the same slice of each position; v4 rounds the amounts owed up.
        (uint256 owed0, uint256 owed1) = _scalePositions(shares, supply, true);
        _payPool(user, owed0, owed1);
        _pullIdle(user, idle0, idle1);
        return abi.encode(shares, owed0 + idle0, owed1 + idle1);
    }

    /// @dev Add (or remove) `shares / supply` of each position's liquidity. Returns the token amounts owed to the
    /// pool (adding) or received from it (removing).
    function _scalePositions(uint256 shares, uint256 supply, bool add) private returns (uint256 a0, uint256 a1) {
        (int24 fullLower, int24 fullUpper) = _fullRange();
        int256 baseDelta = int256(Math.mulDiv(baseLiquidity(), shares, supply));
        (a0, a1) = _modify(fullLower, fullUpper, BASE_SALT, add ? baseDelta : -baseDelta);
        uint128 managed = managedLiquidity();
        if (managed > 0) {
            int256 managedDelta = int256(Math.mulDiv(managed, shares, supply));
            (uint256 m0, uint256 m1) =
                _modify(managedLower, managedUpper, MANAGED_SALT, add ? managedDelta : -managedDelta);
            (a0, a1) = (a0 + m0, a1 + m1);
        }
    }

    function _withdrawCallback(bytes memory args) private returns (bytes memory) {
        (address user, uint256 shares, uint256 supply) = abi.decode(args, (address, uint256, uint256));
        _collectFees();
        uint256 out0 = Math.mulDiv(_balance(0), shares, supply);
        uint256 out1 = Math.mulDiv(_balance(1), shares, supply);

        (uint256 got0, uint256 got1) = _scalePositions(shares, supply, false);
        _takeFromPool(got0, got1); // into the vault, then out with the idle share
        out0 += got0;
        out1 += got1;
        PoolKey memory key = hook.poolKey();
        IERC20(Currency.unwrap(key.currency0)).safeTransfer(user, out0);
        IERC20(Currency.unwrap(key.currency1)).safeTransfer(user, out1);
        return abi.encode(out0, out1);
    }

    function _rebalanceCallback(bytes memory args) private {
        (int24 tickLower, int24 tickUpper) = abi.decode(args, (int24, int24));
        _collectFees();

        // 1. Pull the old managed range out entirely.
        uint128 oldManaged = managedLiquidity();
        if (oldManaged > 0) {
            (uint256 a0, uint256 a1) = _modify(managedLower, managedUpper, MANAGED_SALT, -int256(uint256(oldManaged)));
            _takeFromPool(a0, a1);
        }

        // 2. Trim the base layer to BASE_BPS of total value (spot price; the migration guard keeps spot near TWAP).
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(_poolId());
        (int24 fullLower, int24 fullUpper) = _fullRange();
        uint128 base = baseLiquidity();
        uint256 baseValue = GhostMath.valueOf(
            base, sqrtPrice, TickMath.getSqrtPriceAtTick(fullLower), TickMath.getSqrtPriceAtTick(fullUpper)
        );
        uint256 total = baseValue + GhostMath.valueOfAmounts(_balance(0), _balance(1), sqrtPrice);
        uint256 targetBase = total * BASE_BPS / 10_000;
        if (baseValue > targetBase && baseValue > 0) {
            uint256 remove = Math.mulDiv(base, baseValue - targetBase, baseValue);
            (uint256 b0, uint256 b1) = _modify(fullLower, fullUpper, BASE_SALT, -int256(remove));
            _takeFromPool(b0, b1);
        }

        // 3. Put as much of the idle balance as fits into the new range; the rest stays idle (no swap).
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            _balance(0),
            _balance(1)
        );
        if (liquidity > 0) {
            (uint256 owed0, uint256 owed1) = _modify(tickLower, tickUpper, MANAGED_SALT, int256(uint256(liquidity)));
            _payPool(address(this), owed0, owed1);
        }
    }

    // ---------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------

    /// @dev Modify a vault position. Returns what the vault owes the pool (adding) or is owed (removing), as
    /// positive numbers. Earned fees are collected separately by `_collectFees`, so they are zero here.
    function _modify(int24 lower, int24 upper, bytes32 salt, int256 liquidityDelta)
        private
        returns (uint256 amount0, uint256 amount1)
    {
        if (liquidityDelta == 0) return (0, 0);
        (BalanceDelta delta,) =
            poolManager.modifyLiquidity(hook.poolKey(), ModifyLiquidityParams(lower, upper, liquidityDelta, salt), "");
        int128 d0 = delta.amount0();
        int128 d1 = delta.amount1();
        amount0 = uint256(uint128(d0 < 0 ? -d0 : d0));
        amount1 = uint256(uint128(d1 < 0 ? -d1 : d1));
    }

    /// @dev Touch both positions with a zero change: v4 pays out their earned fees, which become idle balance.
    function _collectFees() private {
        PoolKey memory key = hook.poolKey();
        (int24 fullLower, int24 fullUpper) = _fullRange();
        if (baseLiquidity() > 0) _collectFrom(key, fullLower, fullUpper, BASE_SALT);
        if (managedLiquidity() > 0) _collectFrom(key, managedLower, managedUpper, MANAGED_SALT);
    }

    function _collectFrom(PoolKey memory key, int24 lower, int24 upper, bytes32 salt) private {
        (BalanceDelta fees,) = poolManager.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, 0, salt), "");
        _takeFromPool(uint256(uint128(fees.amount0())), uint256(uint128(fees.amount1())));
    }

    function _payPool(address payer, uint256 amount0, uint256 amount1) private {
        PoolKey memory key = hook.poolKey();
        key.currency0.settle(poolManager, payer, amount0, false);
        key.currency1.settle(poolManager, payer, amount1, false);
    }

    function _takeFromPool(uint256 amount0, uint256 amount1) private {
        PoolKey memory key = hook.poolKey();
        key.currency0.take(poolManager, address(this), amount0, false);
        key.currency1.take(poolManager, address(this), amount1, false);
    }

    function _pullIdle(address user, uint256 amount0, uint256 amount1) private {
        PoolKey memory key = hook.poolKey();
        if (amount0 > 0) IERC20(Currency.unwrap(key.currency0)).safeTransferFrom(user, address(this), amount0);
        if (amount1 > 0) IERC20(Currency.unwrap(key.currency1)).safeTransferFrom(user, address(this), amount1);
    }

    function _totalAmountsAt(uint160 sqrtPrice) private view returns (uint256 amount0, uint256 amount1) {
        (int24 fullLower, int24 fullUpper) = _fullRange();
        (amount0, amount1) = GhostMath.amountsOf(
            baseLiquidity(), sqrtPrice, TickMath.getSqrtPriceAtTick(fullLower), TickMath.getSqrtPriceAtTick(fullUpper)
        );
        uint128 managed = managedLiquidity();
        if (managed > 0) {
            (uint256 m0, uint256 m1) = GhostMath.amountsOf(
                managed, sqrtPrice, TickMath.getSqrtPriceAtTick(managedLower), TickMath.getSqrtPriceAtTick(managedUpper)
            );
            (amount0, amount1) = (amount0 + m0, amount1 + m1);
        }
        amount0 += _balance(0);
        amount1 += _balance(1);
    }

    function _liquidity(int24 lower, int24 upper, bytes32 salt) private view returns (uint128) {
        bytes32 positionId = Position.calculatePositionKey(address(this), lower, upper, salt);
        return poolManager.getPositionLiquidity(_poolId(), positionId);
    }

    function _balance(uint8 which) private view returns (uint256) {
        PoolKey memory key = hook.poolKey();
        Currency c = which == 0 ? key.currency0 : key.currency1;
        return IERC20(Currency.unwrap(c)).balanceOf(address(this));
    }

    function _fullRange() private view returns (int24, int24) {
        int24 spacing = hook.poolKey().tickSpacing;
        return (TickMath.minUsableTick(spacing), TickMath.maxUsableTick(spacing));
    }

    /// @dev Rounding head-room for a deposit. Holdings are read rounded down but the pool charges new liquidity
    /// rounded up, and that gap scales with the deposit's size relative to the vault: up to (deposit / holdings + 1)
    /// wei per position, plus 1 wei for the idle slice. Found by `testFuzz_depositNeverChargesMoreThanMax`.
    function _buffer(uint256 max, uint256 total) private pure returns (uint256) {
        return 3 + 2 * (max / total + 1);
    }

    function _less(uint256 x, uint256 y) private pure returns (uint256) {
        return x > y ? x - y : 0;
    }

    function _poolId() private view returns (PoolId) {
        return hook.poolKey().toId();
    }
}
