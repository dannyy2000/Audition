// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BaseCustomAccounting} from "@openzeppelin/uniswap-hooks/base/BaseCustomAccounting.sol";
import {AuditionHook} from "../src/AuditionHook.sol";
import {ContestRegistry} from "../src/ContestRegistry.sol";
import {GhostMath} from "../src/libraries/GhostMath.sol";

/// @notice R1: can an attacker wash-trade inside a ghost's range to inflate its score more cheaply than it costs?
///
/// The same epoch is played twice from the same state: once with organic flow only, once with organic flow plus
/// wash round-trips inside the ghost's range. Cost = value the attacker loses (fees, all paid to the vault's
/// depositors). Gain = extra ghost return x the ghost's capital.
///
/// Theory: gain / cost = ghost liquidity / vault liquidity, so capping ghost liquidity at rho x vault liquidity
/// bounds gain <= rho x cost.
contract R1WashTradeTest is Test, Deployers {
    using StateLibrary for *;

    uint32 constant EPOCH = 3600;
    int24 constant GRID = 600;
    int24 constant GHOST_LOWER = -600;
    int24 constant GHOST_UPPER = 600;
    uint256 constant CAPITAL = 10e18; // deliberately as large as the vault, to make the attack attractive
    uint256 constant ROUND_TRIPS = 20;

    AuditionHook hook;
    ContestRegistry half; // rho = 0.5: the recommended setting
    ContestRegistry capped; // rho = 1: break-even
    ContestRegistry uncapped; // no effective cap
    address attacker = makeAddr("attacker");
    uint256 epoch;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_DONATE_FLAG
        );
        address hookAddress = address(flags ^ (uint160(0x4444) << 144));
        deployCodeTo("src/AuditionHook.sol:AuditionHook", abi.encode(manager, GRID, int24(9116), EPOCH), hookAddress);
        hook = AuditionHook(hookAddress);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);

        // A small vault: 10 + 10 tokens in the full-range base layer.
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams(10e18, 10e18, 0, 0, type(uint256).max, 0, 0, bytes32(0))
        );

        half = new ContestRegistry(hook, _config(0.5e18));
        capped = new ContestRegistry(hook, _config(1e18));
        uncapped = new ContestRegistry(hook, _config(1e30));

        MockERC20(Currency.unwrap(currency0)).mint(attacker, 1e30);
        MockERC20(Currency.unwrap(currency1)).mint(attacker, 1e30);
        vm.startPrank(attacker);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        // Warm up so the scored epoch has snapshots before and after it.
        epoch = hook.currentEpoch() + 1;
        _toEpoch(epoch - 1);
        _organicFlow(epoch - 1);
    }

    function test_washTrading_capDecidesWhetherTheAttackPays() public {
        (uint256 gainHalf, uint256 gainCapped, uint256 gainUncapped, uint256 cost) = _playEpochTwice(false);

        console2.log("attacker cost (token1 wei):", cost);
        console2.log("ghost gain, rho = 0.5:     ", gainHalf);
        console2.log("ghost gain, rho = 1:       ", gainCapped);
        console2.log("ghost gain, no cap:        ", gainUncapped);

        assertGt(cost, 0);
        // rho = 0.5: each unit of fake score costs about two units, paid to depositors.
        assertApproxEqRel(gainHalf * 2, cost, 0.01e18, "rho = 0.5: gain is half the cost");
        assertLt(gainHalf, cost * 51 / 100, "rho = 0.5: attack loses money");
        // rho = 1: break-even. A cap of exactly 1 is not a safety margin.
        assertApproxEqRel(gainCapped, cost, 0.01e18, "rho = 1: gain equals cost");
        // No cap: the same attack buys score far more cheaply than it costs. The cap is doing the work.
        assertGt(gainUncapped, cost * 10, "no cap: attack is very profitable");
    }

    /// The ratio matches the theory: gain / cost = ghost liquidity / vault liquidity.
    function test_gainToCostRatioMatchesLiquidityRatio() public {
        (,, uint256 gainUncapped, uint256 cost) = _playEpochTwice(false);
        uint160 sqrtStart = TickMath.getSqrtPriceAtTick(hook.boundaryTick(epoch));
        uint128 ghostLiquidity = GhostMath.liquidityFor(
            CAPITAL, sqrtStart, TickMath.getSqrtPriceAtTick(GHOST_LOWER), TickMath.getSqrtPriceAtTick(GHOST_UPPER)
        );
        uint256 expectedRatio = uint256(ghostLiquidity) * 1e18 / hook.baseLiquidity();
        uint256 measuredRatio = gainUncapped * 1e18 / cost;
        console2.log("liquidity ratio (1e18):", expectedRatio);
        console2.log("gain / cost     (1e18):", measuredRatio);
        assertApproxEqRel(measuredRatio, expectedRatio, 0.05e18); // within 5%
    }

    /// A depositor pulls half the vault out before the wash trades. The cap uses the epoch's lowest vault liquidity,
    /// so the bound still holds. (Capping by the epoch-start liquidity instead would let the ghost gain about twice
    /// the attacker's cost at rho = 1.)
    function test_withdrawalBeforeWashTrading_boundStillHolds() public {
        (uint256 gainHalf, uint256 gainCapped,, uint256 cost) = _playEpochTwice(true);
        console2.log("after withdrawal - cost:", cost);
        console2.log("  gain rho = 0.5:       ", gainHalf);
        console2.log("  gain rho = 1:         ", gainCapped);
        assertApproxEqRel(gainCapped, cost, 0.01e18, "rho = 1 stays break-even");
        assertLt(gainHalf, cost * 51 / 100, "rho = 0.5: attack loses money");
    }

    /// Depositing a large amount in the same epoch as the reveal can't raise the cap for the epoch being scored.
    function test_depositBeforeRevealDoesNotChangeScore() public {
        _toEpoch(epoch);
        _organicFlow(epoch);
        vm.startPrank(attacker);
        for (uint256 i; i < ROUND_TRIPS; i++) {
            _swapTo(TickMath.getSqrtPriceAtTick(500));
            _swapTo(TickMath.getSqrtPriceAtTick(-500));
        }
        vm.stopPrank();
        _toEpoch(epoch + 1);
        int256 before = uncapped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);
        int256 beforeHalf = half.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);

        // Whale deposit, 100x the vault, right before revealing.
        vm.startPrank(attacker);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams(1000e18, 1000e18, 0, 0, type(uint256).max, 0, 0, bytes32(0))
        );
        vm.stopPrank();

        assertEq(half.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER), beforeHalf);
        assertEq(uncapped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER), before);
    }

    // ---------------------------------------------------------------

    function _withdrawHalf() internal {
        hook.removeLiquidity(
            BaseCustomAccounting.RemoveLiquidityParams(
                hook.balanceOf(address(this)) / 2, 0, 0, type(uint256).max, 0, 0, bytes32(0)
            )
        );
    }

    /// @param withdrawHalfFirst In both worlds, the main depositor withdraws half the vault early in the epoch, so
    /// wash trading runs against a thinner vault than the one at the epoch's start.
    function _playEpochTwice(bool withdrawHalfFirst)
        internal
        returns (uint256 gainHalf, uint256 gainCapped, uint256 gainUncapped, uint256 cost)
    {
        uint256 snapshot = vm.snapshotState();

        // World A: organic flow only.
        _toEpoch(epoch);
        if (withdrawHalfFirst) _withdrawHalf();
        _organicFlow(epoch);
        _toEpoch(epoch + 1);
        int256 cleanHalf = half.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);
        int256 cleanCapped = capped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);
        int256 cleanUncapped = uncapped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);

        vm.revertToState(snapshot);

        // World B: same organic flow, plus wash round-trips inside the ghost's range.
        _toEpoch(epoch);
        if (withdrawHalfFirst) _withdrawHalf();
        _organicFlow(epoch);
        uint160 endPrice = _price();
        uint256 before0 = currency0.balanceOf(attacker);
        uint256 before1 = currency1.balanceOf(attacker);
        vm.startPrank(attacker);
        for (uint256 i; i < ROUND_TRIPS; i++) {
            _swapTo(TickMath.getSqrtPriceAtTick(500));
            _swapTo(TickMath.getSqrtPriceAtTick(-500));
        }
        _swapTo(endPrice); // leave the price where organic flow left it
        vm.stopPrank();
        cost = _valueLost(before0, before1, endPrice);
        _toEpoch(epoch + 1);
        int256 washedHalf = half.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);
        int256 washedCapped = capped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);
        int256 washedUncapped = uncapped.epochReturnWad(epoch, GHOST_LOWER, GHOST_UPPER);

        gainHalf = _gain(washedHalf - cleanHalf);
        gainCapped = _gain(washedCapped - cleanCapped);
        gainUncapped = _gain(washedUncapped - cleanUncapped);
    }

    /// Only the scoring rules matter here (capital and the liquidity cap); the season settings are placeholders.
    function _config(uint256 liquidityCapWad) internal view returns (ContestRegistry.Config memory c) {
        uint256[] memory checkpoints = new uint256[](1);
        uint256[] memory bars = new uint256[](1);
        (checkpoints[0], bars[0]) = (2, 1e18);
        c = ContestRegistry.Config({
            slots: 1,
            startEpoch: hook.currentEpoch() + 1,
            epochsPerDay: 1,
            capital: CAPITAL,
            entryStake: 0,
            minWidth: 1200,
            liquidityCapWad: liquidityCapWad,
            checkpointDays: checkpoints,
            barsWad: bars
        });
    }

    function _gain(int256 deltaReturnWad) internal pure returns (uint256) {
        return deltaReturnWad <= 0 ? 0 : uint256(deltaReturnWad) * CAPITAL / 1e18;
    }

    function _valueLost(uint256 before0, uint256 before1, uint160 sqrtPrice) internal view returns (uint256) {
        uint256 before = GhostMath.valueOfAmounts(before0, before1, sqrtPrice);
        uint256 afterValue =
            GhostMath.valueOfAmounts(currency0.balanceOf(attacker), currency1.balanceOf(attacker), sqrtPrice);
        return before > afterValue ? before - afterValue : 0;
    }

    function _organicFlow(uint256 e) internal {
        uint256 t0 = hook.epochStart(e);
        int24[4] memory path = [int24(200), -150, 120, -30];
        for (uint256 k; k < path.length; k++) {
            vm.warp(t0 + 600 + k * 600);
            _swapTo(TickMath.getSqrtPriceAtTick(path[k]));
        }
    }

    function _toEpoch(uint256 e) internal {
        uint256 t = hook.epochStart(e) + 10;
        if (block.timestamp < t) vm.warp(t);
        hook.checkpoint();
    }

    function _price() internal view returns (uint160 p) {
        (p,,,) = manager.getSlot0(key.toId());
    }

    function _swapTo(uint160 target) internal {
        uint160 p = _price();
        if (p == target) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: target < p, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }
}
