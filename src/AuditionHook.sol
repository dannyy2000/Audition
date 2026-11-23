// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {BaseCustomAccounting} from "@openzeppelin/uniswap-hooks/base/BaseCustomAccounting.sol";
import {Oracle} from "@openzeppelin/uniswap-hooks/oracles/panoptic/libraries/Oracle.sol";
import {BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {GhostMath} from "./libraries/GhostMath.sol";

/// @title AuditionHook
/// @notice Owns all liquidity in one Uniswap v4 pool, keeps a TWAP oracle, and records the fee-growth snapshots
/// that ghost positions are scored from.
///
/// What this version does (Update 1 scope):
/// - The hook is the only LP. Outside `modifyLiquidity` reverts (`BaseCustomAccounting`), so JIT is impossible.
/// - Deposits go into one hook-owned full-range "base layer", so every price move pays fees.
/// - Fees stay in the hook (the vault) instead of going to whoever touched the position.
/// - Donations revert: they would move the fee meter without any price movement.
/// - A TWAP oracle records one observation per block in `beforeSwap`. It uses the Panoptic-derived `Oracle`
///   library shipped in OpenZeppelin uniswap-hooks; the wiring follows OZ's `BaseOracleHook`, which can't be
///   inherited alongside `BaseCustomAccounting` (both declare `error PoolNotInitialized()`).
/// - Ghost grid: whenever the price crosses a tick on a coarse grid, the hook snapshots fee growth on the far
///   side of that tick, exactly as v4 does for its own initialized ticks. Any grid-aligned ghost range can then
///   read its fee growth inside, and GhostMath turns that into fees.
///
/// Vault share accounting here is pro-rata to base-layer liquidity; full NAV accounting (idle fees, manager
/// ranges, high-water mark) comes with `AuditionVault` in Update 2.
contract AuditionHook is BaseCustomAccounting, ERC20 {
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;
    using CurrencySettler for Currency;
    using Oracle for Oracle.Observation[65535];

    error DonationsDisabled();
    error NativeCurrencyUnsupported();
    error InvalidGridSpacing();
    error OffGrid();
    error ZeroLiquidity();
    error FirstDepositTooSmall();
    error SnapshotMissing(uint256 epoch);
    error HistoryExpired(uint256 epoch);

    /// @notice Ghost ranges must start and end on multiples of this many ticks.
    int24 public immutable GRID_SPACING;

    /// @notice Length of one audition epoch, in seconds. Epoch 0 starts at `GENESIS`.
    uint32 public immutable EPOCH_LENGTH;
    uint64 public immutable GENESIS;

    /// @notice Pool state at the start of an epoch. Recorded by the first swap of the epoch, or by anyone calling
    /// `checkpoint()`. Nothing in the pool changes without a swap, so the state seen by the first touch of an
    /// epoch is exactly the state at its boundary.
    struct EpochSnapshot {
        uint256 feeGrowth0X128;
        uint256 feeGrowth1X128;
        int56 tickCumulative; // oracle tick cumulative at the boundary time
        int24 tick;
        bool recorded;
        uint128 minBaseLiquidity; // lowest vault liquidity at any moment of the epoch (caps ghost liquidity, R1)
    }

    mapping(uint256 epoch => EpochSnapshot) internal _epochSnapshots;

    /// @notice For each grid tick, its `outside` values at the start of the last two epochs in which it flipped.
    /// Enough to rebuild any ghost's fee growth at the start of the previous or current epoch, which is all a
    /// reveal (allowed only in the epoch right after) needs.
    struct GridHistory {
        uint64 newerEpochPlusOne; // 0 = empty
        uint64 olderEpochPlusOne;
        uint256 newer0;
        uint256 newer1;
        uint256 older0;
        uint256 older1;
    }

    mapping(int24 tick => GridHistory) internal _gridHistory;

    /// @notice Salt of the hook's full-range base position.
    bytes32 public constant BASE_SALT = bytes32(0);

    /// @notice Shares locked forever on the first deposit, so the share price can't be inflated.
    uint256 public constant DEAD_SHARES = 1000;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice Fee growth on the far side of each grid tick (same meaning as v4's `feeGrowthOutside`).
    /// @dev All grid ticks start at zero: at pool creation fee growth is zero, so that matches v4's rule for
    /// initializing a tick. From then on every crossing is recorded, so no tick ever needs initializing.
    struct GridOutside {
        uint256 feeGrowth0X128;
        uint256 feeGrowth1X128;
    }

    mapping(int24 tick => GridOutside) public gridOutside;

    // Transient storage: pool state at the start of the current swap, read again in afterSwap.
    bytes32 private constant T_SQRT_PRICE = keccak256("audition.beforeSwap.sqrtPrice");
    bytes32 private constant T_TICK = keccak256("audition.beforeSwap.tick");
    bytes32 private constant T_GROWTH0 = keccak256("audition.beforeSwap.feeGrowth0");
    bytes32 private constant T_GROWTH1 = keccak256("audition.beforeSwap.feeGrowth1");

    /// @notice Largest tick change per block the truncated oracle series accepts (Panoptic oracle parameter).
    int24 public immutable MAX_ABS_TICK_DELTA;

    /// @notice Oracle ring buffer: where the latest observation is, and how many are stored.
    struct ObservationState {
        uint16 index;
        uint16 cardinality;
        uint16 cardinalityNext;
    }

    Oracle.Observation[65535] public observations;
    ObservationState public oracleState;

    event GridCrossed(int24 indexed tick, uint256 feeGrowth0X128, uint256 feeGrowth1X128);
    event IncreaseObservationCardinalityNext(uint16 previous, uint16 next);

    event EpochCheckpointed(uint256 indexed epoch, int24 tick, int56 tickCumulative);

    constructor(IPoolManager _poolManager, int24 gridSpacing, int24 maxAbsTickDelta, uint32 epochLength)
        BaseHook(_poolManager)
        ERC20("Audition Vault Share", "AUDV")
    {
        if (gridSpacing <= 0) revert InvalidGridSpacing();
        GRID_SPACING = gridSpacing;
        MAX_ABS_TICK_DELTA = maxAbsTickDelta;
        EPOCH_LENGTH = epochLength;
        GENESIS = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------
    // Permissions
    // ---------------------------------------------------------------

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true, // bind to one pool, check grid and currencies
            afterInitialize: true, // start the oracle
            beforeAddLiquidity: true, // revert: liquidity only via the hook
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true, // revert: liquidity only via the hook
            afterRemoveLiquidity: false,
            beforeSwap: true, // oracle observation + remember the starting state
            afterSwap: true, // record ghost-grid crossings
            beforeDonate: true, // revert: donations would fake fee growth
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ---------------------------------------------------------------
    // Pool lifecycle hooks
    // ---------------------------------------------------------------

    function _beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        internal
        override
        returns (bytes4)
    {
        if (key.currency0.isAddressZero()) revert NativeCurrencyUnsupported();
        if (GRID_SPACING % key.tickSpacing != 0) revert InvalidGridSpacing();
        return super._beforeInitialize(sender, key, sqrtPriceX96);
    }

    /// @dev Start the oracle with one observation at the initial tick.
    function _afterInitialize(address, PoolKey calldata, uint160, int24 tick) internal override returns (bytes4) {
        (uint16 cardinality, uint16 cardinalityNext) = observations.initialize(uint32(block.timestamp), tick);
        oracleState = ObservationState({index: 0, cardinality: cardinality, cardinalityNext: cardinalityNext});
        return this.afterInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(id);
        (uint256 growth0, uint256 growth1) = poolManager.getFeeGrowthGlobals(id);

        // First swap of an epoch: record the boundary state before this swap changes anything.
        _checkpoint(tick, growth0, growth1);

        // Remember the starting state for afterSwap's grid crossings.
        _tstore(T_SQRT_PRICE, sqrtPriceX96);
        _tstore(T_TICK, uint256(int256(tick)));
        _tstore(T_GROWTH0, growth0);
        _tstore(T_GROWTH1, growth1);

        // Oracle: at most one observation per block, at the tick before this block's first swap.
        ObservationState memory state = oracleState;
        (state.index, state.cardinality) = observations.write(
            state.index, uint32(block.timestamp), tick, state.cardinality, state.cardinalityNext, MAX_ABS_TICK_DELTA
        );
        oracleState = state;

        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        int24 tickBefore = int24(int256(_tload(T_TICK)));
        (uint160 sqrtAfter, int24 tickAfter,,) = poolManager.getSlot0(key.toId());
        if (_floorToGrid(tickBefore) != _floorToGrid(tickAfter)) {
            _crossGrid(key.toId(), tickBefore, tickAfter, sqrtAfter);
        }
        return (this.afterSwap.selector, 0);
    }

    function _beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert DonationsDisabled();
    }

    // ---------------------------------------------------------------
    // Ghost grid
    // ---------------------------------------------------------------

    /// @notice Fee growth per unit of liquidity inside a grid-aligned range, as v4 would report it for a real
    /// position there. A ghost's fees over a period are its liquidity times the change in this value.
    function ghostFeeGrowthInside(int24 tickLower, int24 tickUpper)
        public
        view
        returns (uint256 inside0X128, uint256 inside1X128)
    {
        _checkGrid(tickLower, tickUpper);
        PoolId id = poolKey().toId();
        (, int24 tick,,) = poolManager.getSlot0(id);
        (uint256 global0, uint256 global1) = poolManager.getFeeGrowthGlobals(id);
        GridOutside memory lower = gridOutside[tickLower];
        GridOutside memory upper = gridOutside[tickUpper];
        return GhostMath.feeGrowthInside(
            tick,
            tickLower,
            tickUpper,
            global0,
            global1,
            lower.feeGrowth0X128,
            lower.feeGrowth1X128,
            upper.feeGrowth0X128,
            upper.feeGrowth1X128
        );
    }

    /// @dev Flip every grid tick the swap crossed, using fee growth at the moment the price passed that tick.
    ///
    /// The hook only sees the pool before and after the swap. Fee growth per unit of liquidity grows in exact
    /// proportion to the price move: in sqrt(price) when the price rises (token1 is paid in), and in
    /// 1/sqrt(price) when it falls (token0 is paid in). So the value at each crossed tick is interpolated
    /// along the move. Only the input token's fee growth changes during a swap.
    function _crossGrid(PoolId id, int24 tickBefore, int24 tickAfter, uint160 sqrtAfter) private {
        uint256 sqrtBefore = _tload(T_SQRT_PRICE);
        (uint256 growth0After, uint256 growth1After) = poolManager.getFeeGrowthGlobals(id);
        int24 spacing = GRID_SPACING;

        unchecked {
            if (tickAfter > tickBefore) {
                // Price rose: grid ticks in (tickBefore, tickAfter] move from above to below the price.
                uint256 growth1Before = _tload(T_GROWTH1);
                uint256 delta1 = growth1After - growth1Before;
                uint256 span = sqrtAfter - sqrtBefore;
                for (int24 g = _floorToGrid(tickBefore) + spacing; g <= tickAfter; g += spacing) {
                    uint256 sqrtG = TickMath.getSqrtPriceAtTick(g);
                    uint256 growth1AtG = growth1Before + FullMath.mulDiv(delta1, sqrtG - sqrtBefore, span);
                    _flip(g, growth0After, growth1AtG);
                }
            } else {
                // Price fell: grid ticks in (tickAfter, tickBefore] move from below to above the price.
                // Share of the 1/sqrt(price) move done at g: (sB - sG) * sA / ((sB - sA) * sG).
                uint256 growth0Before = _tload(T_GROWTH0);
                uint256 delta0 = growth0After - growth0Before;
                uint256 span = sqrtBefore - sqrtAfter;
                for (int24 g = _floorToGrid(tickBefore); g > tickAfter; g -= spacing) {
                    uint256 sqrtG = TickMath.getSqrtPriceAtTick(g);
                    uint256 part = FullMath.mulDiv(delta0, sqrtBefore - sqrtG, span);
                    uint256 growth0AtG = growth0Before + FullMath.mulDiv(part, sqrtAfter, sqrtG);
                    _flip(g, growth0AtG, growth1After);
                }
            }
        }
    }

    /// @dev Same as v4's Tick.cross: outside becomes global minus outside. On a tick's first flip in an epoch,
    /// first save its current value: that is its value at the start of this epoch.
    function _flip(int24 tick, uint256 global0, uint256 global1) private {
        GridOutside storage o = gridOutside[tick];
        GridHistory storage h = _gridHistory[tick];
        uint64 epochPlusOne = uint64(currentEpoch() + 1);
        if (h.newerEpochPlusOne != epochPlusOne) {
            (h.olderEpochPlusOne, h.older0, h.older1) = (h.newerEpochPlusOne, h.newer0, h.newer1);
            (h.newerEpochPlusOne, h.newer0, h.newer1) = (epochPlusOne, o.feeGrowth0X128, o.feeGrowth1X128);
        }
        unchecked {
            o.feeGrowth0X128 = global0 - o.feeGrowth0X128;
            o.feeGrowth1X128 = global1 - o.feeGrowth1X128;
        }
        emit GridCrossed(tick, o.feeGrowth0X128, o.feeGrowth1X128);
    }

    function _floorToGrid(int24 tick) internal view returns (int24) {
        int24 spacing = GRID_SPACING;
        int24 compressed = tick / spacing;
        if (tick < 0 && tick % spacing != 0) compressed--;
        return compressed * spacing;
    }

    // ---------------------------------------------------------------
    // Epochs
    // ---------------------------------------------------------------

    function currentEpoch() public view returns (uint256) {
        return (block.timestamp - GENESIS) / EPOCH_LENGTH;
    }

    function epochStart(uint256 epoch) public view returns (uint256) {
        return GENESIS + epoch * EPOCH_LENGTH;
    }

    /// @notice Record the current epoch's boundary state if nobody has yet. Anyone can call; keepers and the
    /// contest registry do so every epoch so that quiet epochs (no swaps) still get a snapshot.
    function checkpoint() external {
        _checkpointNow();
    }

    function _checkpointNow() private {
        (, int24 tick,,) = poolManager.getSlot0(poolKey().toId());
        (uint256 growth0, uint256 growth1) = poolManager.getFeeGrowthGlobals(poolKey().toId());
        _checkpoint(tick, growth0, growth1);
    }

    function _checkpoint(int24 tick, uint256 growth0, uint256 growth1) private {
        uint256 epoch = currentEpoch();
        if (_epochSnapshots[epoch].recorded) return;
        ObservationState memory state = oracleState;
        if (state.cardinality == 0) revert PoolNotInitialized();
        (int56 cumulativeNow,) = observations.observeSingle(
            uint32(block.timestamp), 0, tick, state.index, state.cardinality, MAX_ABS_TICK_DELTA
        );
        // The tick has not changed since the boundary, so step the cumulative back to the boundary time.
        int56 cumulative = cumulativeNow - int56(tick) * int56(uint56(block.timestamp - epochStart(epoch)));
        _epochSnapshots[epoch] = EpochSnapshot(growth0, growth1, cumulative, tick, true, baseLiquidity());
        emit EpochCheckpointed(epoch, tick, cumulative);
    }

    function epochSnapshot(uint256 epoch) public view returns (EpochSnapshot memory s) {
        s = _epochSnapshots[epoch];
        if (!s.recorded) revert SnapshotMissing(epoch);
    }

    /// @notice Price used for valuations at the start of `epoch`: the TWAP tick over the previous epoch.
    /// Needs snapshots for `epoch - 1` and `epoch`. A price push inside one block barely moves an hour's average.
    function boundaryTick(uint256 epoch) public view returns (int24) {
        int56 delta = epochSnapshot(epoch).tickCumulative - epochSnapshot(epoch - 1).tickCumulative;
        int56 w = int56(uint56(EPOCH_LENGTH));
        int24 average = int24(delta / w);
        if (delta < 0 && delta % w != 0) average--;
        return average;
    }

    /// @notice Fee growth inside a grid-aligned range as it was at the start of `epoch`.
    /// @dev Only the start of the current or previous epoch can be rebuilt (grid history keeps two epochs).
    function ghostFeeGrowthInsideAt(uint256 epoch, int24 tickLower, int24 tickUpper)
        public
        view
        returns (uint256 inside0X128, uint256 inside1X128)
    {
        _checkGrid(tickLower, tickUpper);
        if (currentEpoch() > epoch + 1) revert HistoryExpired(epoch);
        EpochSnapshot memory s = epochSnapshot(epoch);
        GridOutside memory lower = _outsideAt(tickLower, epoch);
        GridOutside memory upper = _outsideAt(tickUpper, epoch);
        return GhostMath.feeGrowthInside(
            s.tick,
            tickLower,
            tickUpper,
            s.feeGrowth0X128,
            s.feeGrowth1X128,
            lower.feeGrowth0X128,
            lower.feeGrowth1X128,
            upper.feeGrowth0X128,
            upper.feeGrowth1X128
        );
    }

    /// @dev A grid tick's outside value at the start of `epoch`: the value saved at its first flip in the earliest
    /// epoch >= `epoch` in which it flipped, or its current value if it has not flipped since.
    function _outsideAt(int24 tick, uint256 epoch) private view returns (GridOutside memory) {
        GridHistory storage h = _gridHistory[tick];
        if (h.olderEpochPlusOne > epoch) return GridOutside(h.older0, h.older1);
        if (h.newerEpochPlusOne > epoch) return GridOutside(h.newer0, h.newer1);
        return gridOutside[tick];
    }

    function _checkGrid(int24 tickLower, int24 tickUpper) private view {
        if (tickLower >= tickUpper || tickLower % GRID_SPACING != 0 || tickUpper % GRID_SPACING != 0) {
            revert OffGrid();
        }
    }

    // ---------------------------------------------------------------
    // TWAP
    // ---------------------------------------------------------------

    /// @notice Time-weighted average tick over the last `window` seconds (rounded towards negative infinity).
    /// @dev If the oracle has less history than `window`, it averages over the history it has; with no history
    /// at all it returns the current tick. Grow the history with `increaseObservationCardinalityNext`.
    function twapTick(uint32 window) public view returns (int24) {
        ObservationState memory state = oracleState;
        if (state.cardinality == 0) revert PoolNotInitialized();
        (, int24 tick,,) = poolManager.getSlot0(poolKey().toId());

        Oracle.Observation memory oldest = observations[(state.index + 1) % state.cardinality];
        if (!oldest.initialized) oldest = observations[0];
        uint32 age = uint32(block.timestamp) - oldest.blockTimestamp;
        if (window > age) window = age;
        if (window == 0) return tick;

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        (int56[] memory cumulatives,) = observations.observe(
            uint32(block.timestamp), secondsAgos, tick, state.index, state.cardinality, MAX_ABS_TICK_DELTA
        );
        int56 delta = cumulatives[1] - cumulatives[0];
        int56 w = int56(uint56(window));
        int24 average = int24(delta / w);
        if (delta < 0 && delta % w != 0) average--;
        return average;
    }

    /// @notice Let the oracle store more observations (more history for longer TWAP windows). Anyone can pay.
    function increaseObservationCardinalityNext(uint16 next) external {
        if (!observations[0].initialized) revert PoolNotInitialized();
        uint16 previous = oracleState.cardinalityNext;
        uint16 grown = observations.grow(previous, next);
        oracleState.cardinalityNext = grown;
        if (grown != previous) emit IncreaseObservationCardinalityNext(previous, grown);
    }

    // ---------------------------------------------------------------
    // Vault liquidity (base layer)
    // ---------------------------------------------------------------

    /// @notice Deposit into the base layer. Records the epoch snapshot first (a deposit changes pool state
    /// without a swap), then tracks the epoch's lowest vault liquidity.
    function addLiquidity(AddLiquidityParams calldata params) public payable override returns (BalanceDelta delta) {
        _checkpointNow();
        delta = super.addLiquidity(params);
        _trackMinLiquidity();
    }

    /// @notice Withdraw from the base layer. A withdrawal lowers the epoch's minimum vault liquidity, and with
    /// it the cap on ghost liquidity, so withdrawing before wash trading can't loosen the R1 bound.
    function removeLiquidity(RemoveLiquidityParams calldata params) public override returns (BalanceDelta delta) {
        _checkpointNow();
        delta = super.removeLiquidity(params);
        _trackMinLiquidity();
    }

    function _trackMinLiquidity() private {
        EpochSnapshot storage s = _epochSnapshots[currentEpoch()];
        uint128 liquidity = baseLiquidity();
        if (liquidity < s.minBaseLiquidity) s.minBaseLiquidity = liquidity;
    }

    /// @notice Liquidity in the hook's full-range base position.
    function baseLiquidity() public view returns (uint128) {
        (int24 lower, int24 upper) = _fullRange();
        bytes32 positionId =
            Position.calculatePositionKey(address(this), lower, upper, keccak256(abi.encode(address(this), BASE_SALT)));
        return poolManager.getPositionLiquidity(poolKey().toId(), positionId);
    }

    /// @dev Deposits always go full range; `tickLower`, `tickUpper` and `userInputSalt` are ignored.
    /// The exact token amounts (rounded up, as v4 charges them) are pulled into the hook here, and the hook then
    /// pays the pool from its own balance, so the position is owned by the hook rather than the depositor.
    function _getAddLiquidity(uint160 sqrtPriceX96, AddLiquidityParams memory params)
        internal
        override
        returns (bytes memory, uint256 shares)
    {
        (int24 lower, int24 upper) = _fullRange();
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, sqrtLower, sqrtUpper, params.amount0Desired, params.amount1Desired
        );
        if (liquidity == 0) revert ZeroLiquidity();

        uint256 amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, true);
        uint256 amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, true);
        PoolKey memory key = poolKey();
        IERC20(Currency.unwrap(key.currency0)).safeTransferFrom(msg.sender, address(this), amount0);
        IERC20(Currency.unwrap(key.currency1)).safeTransferFrom(msg.sender, address(this), amount1);

        uint256 supply = totalSupply();
        shares = supply == 0 ? liquidity : FullMath.mulDiv(liquidity, supply, baseLiquidity());
        return (abi.encode(ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), BASE_SALT)), shares);
    }

    /// @dev `params.liquidity` is the number of shares to burn.
    function _getRemoveLiquidity(RemoveLiquidityParams memory params)
        internal
        view
        override
        returns (bytes memory, uint256 shares)
    {
        (int24 lower, int24 upper) = _fullRange();
        shares = params.liquidity;
        uint256 liquidity = FullMath.mulDiv(shares, baseLiquidity(), totalSupply());
        return (abi.encode(ModifyLiquidityParams(lower, upper, -int256(liquidity), BASE_SALT)), shares);
    }

    function _mint(AddLiquidityParams memory, BalanceDelta, BalanceDelta, uint256 shares) internal override {
        if (totalSupply() == 0) {
            if (shares <= DEAD_SHARES) revert FirstDepositTooSmall();
            _mint(DEAD, DEAD_SHARES);
            shares -= DEAD_SHARES;
        }
        _mint(msg.sender, shares);
    }

    /// @dev The pool paid the principal to the hook; forward it to the withdrawer. Fees stay in the vault.
    function _burn(RemoveLiquidityParams memory, BalanceDelta callerDelta, BalanceDelta feesAccrued, uint256 shares)
        internal
        override
    {
        _burn(msg.sender, shares);
        BalanceDelta principal = callerDelta - feesAccrued;
        PoolKey memory key = poolKey();
        key.currency0.transfer(msg.sender, uint256(int256(principal.amount0())));
        key.currency1.transfer(msg.sender, uint256(int256(principal.amount1())));
    }

    /// @dev The hook, not the caller, owns and pays for every position.
    function _modifyLiquidity(bytes memory params)
        internal
        override
        returns (BalanceDelta callerDelta, BalanceDelta feesAccrued)
    {
        (callerDelta, feesAccrued) = abi.decode(
            poolManager.unlock(abi.encode(CallbackData(address(this), abi.decode(params, (ModifyLiquidityParams))))),
            (BalanceDelta, BalanceDelta)
        );
    }

    /// @dev Keep accrued fees in the vault instead of sending them to whoever touched the position.
    function _handleAccruedFees(CallbackData memory, BalanceDelta, BalanceDelta feesAccrued) internal override {
        PoolKey memory key = poolKey();
        key.currency0.take(poolManager, address(this), uint256(int256(feesAccrued.amount0())), false);
        key.currency1.take(poolManager, address(this), uint256(int256(feesAccrued.amount1())), false);
    }

    function _fullRange() internal view returns (int24, int24) {
        int24 spacing = poolKey().tickSpacing;
        return (TickMath.minUsableTick(spacing), TickMath.maxUsableTick(spacing));
    }

    // ---------------------------------------------------------------
    // Transient storage
    // ---------------------------------------------------------------

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") {
            value := tload(slot)
        }
    }
}
