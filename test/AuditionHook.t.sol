// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {AuditionHook} from "../src/AuditionHook.sol";
import {GhostMath} from "../src/libraries/GhostMath.sol";
import {AuditionSetup} from "./utils/AuditionSetup.sol";

/// @notice AuditionHook: vault-only liquidity, no donations, TWAP, epoch snapshots, and ghost fees.
/// Ghost fees are checked against a "twin": a plain v4 pool (no hook) that holds a real position in the
/// ghost's range and sees the exact same price moves.
contract AuditionHookTest is AuditionSetup {
    using StateLibrary for *;

    int24 constant GRID = 600;
    int24 constant FULL_LOWER = -887220;
    int24 constant FULL_UPPER = 887220;

    // Ghost range used in the fee tests, on the grid.
    int24 constant GHOST_LOWER = -600;
    int24 constant GHOST_UPPER = 1200;
    uint128 constant GHOST_LIQUIDITY = 5e18;
    bytes32 constant TWIN_SALT = bytes32(uint256(1));

    PoolKey twin;
    PoolId twinId;

    function setUp() public {
        _deployAudition(GRID, 3600, 100e18, 100e18);
        hook.increaseObservationCardinalityNext(100);

        // Twin: same tokens and fee, no hook, same base liquidity, plus a real position in the ghost range.
        (twin, twinId) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        _addTwinLiquidity(FULL_LOWER, FULL_UPPER, vault.baseLiquidity(), 0);
        _addTwinLiquidity(GHOST_LOWER, GHOST_UPPER, GHOST_LIQUIDITY, TWIN_SALT);
    }

    // ---------------------------------------------------------------
    // Pool rules
    // ---------------------------------------------------------------

    function test_boundToPool() public view {
        assertEq(address(hook.poolKey().hooks), address(hook));
        assertEq(hook.vault(), address(vault));
        assertGt(vault.baseLiquidity(), 0);
    }

    /// Anyone but the vault is refused, so nobody can drop liquidity in for one block (JIT).
    function test_outsideLiquidityReverts() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
    }

    function test_donationReverts() public {
        vm.expectRevert();
        donateRouter.donate(key, 1e18, 1e18, ZERO_BYTES);
    }

    function test_vaultCanOnlyBeSetOnceByOwner() public {
        vm.expectRevert(AuditionHook.VaultAlreadySet.selector);
        hook.setVault(address(0xBEEF));
        vm.prank(address(0xBAD));
        vm.expectRevert(AuditionHook.NotOwner.selector);
        hook.setVault(address(0xBEEF));
    }

    /// A deposit changes pool state without a swap, so it records the epoch snapshot first, at the pre-deposit
    /// liquidity.
    function test_liquidityChangeCheckpointsFirst() public {
        vm.warp(hook.epochStart(hook.currentEpoch() + 1) + 5);
        uint128 before = manager.getLiquidity(id);
        address alice = makeAddr("alice");
        _fund(alice, 50e18);
        vm.prank(alice);
        vault.deposit(50e18, 50e18, 0);
        AuditionHook.EpochSnapshot memory s = hook.epochSnapshot(hook.currentEpoch());
        assertEq(s.minActiveLiquidity, before);
        assertGt(manager.getLiquidity(id), before);
    }

    /// The epoch's lowest active liquidity drops with a withdrawal and stays at that low after re-depositing.
    function test_minActiveLiquidityTracksWithdrawals() public {
        vm.warp(hook.epochStart(hook.currentEpoch() + 1) + 5);
        hook.checkpoint();
        uint128 full = manager.getLiquidity(id);
        vault.withdraw(vault.balanceOf(address(this)) / 2, 0, 0);
        uint128 halved = manager.getLiquidity(id);
        vault.deposit(100e18, 100e18, 0);
        assertGt(manager.getLiquidity(id), halved);
        assertEq(hook.epochSnapshot(hook.currentEpoch()).minActiveLiquidity, halved);
        assertLt(halved, full);
    }

    // ---------------------------------------------------------------
    // Ghost fees
    // ---------------------------------------------------------------

    /// One swap jumps from below the ghost range to above it, then back: the hook only sees each swap's start
    /// and end, so this checks the interpolation at the grid ticks crossed mid-swap.
    function test_ghostFeesMatchTwin_singleSwapThroughRange() public {
        _swapBoth(TickMath.getSqrtPriceAtTick(-1500));
        (uint256 start0, uint256 start1) = _snapshot();

        _swapBoth(TickMath.getSqrtPriceAtTick(2400)); // up through the whole range in one swap
        _swapBoth(TickMath.getSqrtPriceAtTick(-2000)); // down through it in one swap

        // Both bounds were crossed mid-swap; a naive end-of-swap snapshot would credit zero here.
        (uint256 real0, uint256 real1) = _assertGhostMatchesTwin(start0, start1);
        assertGt(real0, 0);
        assertGt(real1, 0);
    }

    function test_ghostFeesMatchTwin_partialMoves() public {
        (uint256 start0, uint256 start1) = _snapshot();
        _swapBoth(TickMath.getSqrtPriceAtTick(500)); // stays inside
        _swapBoth(TickMath.getSqrtPriceAtTick(1700)); // exits through the upper bound
        _swapBoth(TickMath.getSqrtPriceAtTick(-650)); // exits through the lower bound
        _swapBoth(TickMath.getSqrtPriceAtTick(-600)); // lands exactly on the lower bound
        _swapBoth(TickMath.getSqrtPriceAtTick(1200)); // lands exactly on the upper bound
        _swapBoth(TickMath.getSqrtPriceAtTick(37)); //   back inside
        (uint256 real0, uint256 real1) = _assertGhostMatchesTwin(start0, start1);
        assertGt(real0, 0);
        assertGt(real1, 0);
    }

    function testFuzz_ghostFeesMatchTwin(int24[6] memory targets) public {
        (uint256 start0, uint256 start1) = _snapshot();
        for (uint256 i; i < targets.length; i++) {
            int24 t = int24(bound(targets[i], -6000, 6000));
            (, int24 now_,,) = manager.getSlot0(id);
            if (t == now_) continue;
            _swapBoth(TickMath.getSqrtPriceAtTick(t));
        }
        _assertGhostMatchesTwin(start0, start1);
    }

    function test_offGridRangeReverts() public {
        vm.expectRevert(AuditionHook.OffGrid.selector);
        hook.ghostFeeGrowthInside(-600, 1260);
    }

    // ---------------------------------------------------------------
    // TWAP
    // ---------------------------------------------------------------

    function test_twapAveragesOverTime() public {
        assertEq(hook.twapTick(1800), 0); // no history yet: current tick

        vm.warp(block.timestamp + 600);
        _swap(key, TickMath.getSqrtPriceAtTick(1200)); // tick 0 held for 600s, now 1200
        vm.warp(block.timestamp + 600);

        assertEq(hook.twapTick(600), 1200); // last 600s all at 1200
        assertEq(hook.twapTick(1200), 600); // half at 0, half at 1200
        assertEq(hook.twapTick(1_000_000), 600); // window longer than history: uses all history
    }

    function test_twapIgnoresSameBlockPush() public {
        vm.warp(block.timestamp + 1800);
        _swap(key, TickMath.getSqrtPriceAtTick(6000)); // push the price, same block as the read
        assertEq(hook.twapTick(1800), 0);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// Reads the ghost's starting fee growth and zeroes the twin position's uncollected fees.
    function _snapshot() internal returns (uint256 start0, uint256 start1) {
        (start0, start1) = hook.ghostFeeGrowthInside(GHOST_LOWER, GHOST_UPPER);
        _collectTwin();
    }

    function _assertGhostMatchesTwin(uint256 start0, uint256 start1) internal returns (uint256 real0, uint256 real1) {
        (uint256 end0, uint256 end1) = hook.ghostFeeGrowthInside(GHOST_LOWER, GHOST_UPPER);
        (uint256 ghost0, uint256 ghost1) = GhostMath.feesOf(GHOST_LIQUIDITY, end0 - start0, end1 - start1);
        (real0, real1) = _collectTwin();
        // Same up to fee rounding inside v4 (fee growth per unit of liquidity at different pool liquidity).
        assertApproxEqAbs(ghost0, real0, real0 / 1e6 + 10, "token0 fees");
        assertApproxEqAbs(ghost1, real1, real1 / 1e6 + 10, "token1 fees");
    }

    function _collectTwin() internal returns (uint256 fee0, uint256 fee1) {
        uint256 b0 = currency0.balanceOfSelf();
        uint256 b1 = currency1.balanceOfSelf();
        modifyLiquidityRouter.modifyLiquidity(twin, ModifyLiquidityParams(GHOST_LOWER, GHOST_UPPER, 0, TWIN_SALT), "");
        fee0 = currency0.balanceOfSelf() - b0;
        fee1 = currency1.balanceOfSelf() - b1;
    }

    function _swapBoth(uint160 target) internal {
        _swap(key, target);
        _swap(twin, target);
    }

    function _swap(PoolKey memory k, uint160 target) internal {
        (uint160 p,,,) = manager.getSlot0(k.toId());
        if (p == target) return;
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: target < p, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _addTwinLiquidity(int24 lower, int24 upper, uint128 liquidity, bytes32 salt) internal {
        modifyLiquidityRouter.modifyLiquidity(
            twin, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), ZERO_BYTES
        );
    }
}
