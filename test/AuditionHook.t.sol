// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BaseCustomAccounting} from "@openzeppelin/uniswap-hooks/base/BaseCustomAccounting.sol";
import {AuditionHook} from "../src/AuditionHook.sol";
import {GhostMath} from "../src/libraries/GhostMath.sol";

/// @notice AuditionHook: hook-only liquidity, fees kept in the vault, no donations, TWAP, and ghost fees.
/// Ghost fees are checked against a "twin": a plain v4 pool (no hook) that holds a real position in the
/// ghost's range and sees the exact same price moves.
contract AuditionHookTest is Test, Deployers {
    using StateLibrary for *;

    int24 constant GRID = 600;
    int24 constant FULL_LOWER = -887220;
    int24 constant FULL_UPPER = 887220;
    uint256 constant DEADLINE = type(uint256).max;

    // Ghost range used in the fee tests, on the grid.
    int24 constant GHOST_LOWER = -600;
    int24 constant GHOST_UPPER = 1200;
    uint128 constant GHOST_LIQUIDITY = 5e18;
    bytes32 constant TWIN_SALT = bytes32(uint256(1));

    AuditionHook hook;
    PoolId id;
    PoolKey twin;
    PoolId twinId;

    address alice = makeAddr("alice");

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_DONATE_FLAG
        );
        address hookAddress = address(flags ^ (uint160(0x4444) << 144));
        deployCodeTo(
            "src/AuditionHook.sol:AuditionHook", abi.encode(manager, GRID, int24(9116), uint32(3600)), hookAddress
        );
        hook = AuditionHook(hookAddress);

        (key, id) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        hook.increaseObservationCardinalityNext(100);

        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        _deposit(address(this), 100e18, 100e18);

        // Twin: same tokens and fee, no hook, same base liquidity, plus a real position in the ghost range.
        (twin, twinId) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        _addTwinLiquidity(FULL_LOWER, FULL_UPPER, hook.baseLiquidity(), 0);
        _addTwinLiquidity(GHOST_LOWER, GHOST_UPPER, GHOST_LIQUIDITY, TWIN_SALT);
    }

    // ---------------------------------------------------------------
    // Pool rules
    // ---------------------------------------------------------------

    function test_boundToPool() public view {
        assertEq(address(hook.poolKey().hooks), address(hook));
        assertGt(hook.baseLiquidity(), 0);
    }

    function test_outsideLiquidityReverts() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
    }

    function test_donationReverts() public {
        vm.expectRevert();
        donateRouter.donate(key, 1e18, 1e18, ZERO_BYTES);
    }

    // ---------------------------------------------------------------
    // Vault base layer
    // ---------------------------------------------------------------

    function test_firstDepositLocksDeadShares() public view {
        assertEq(hook.balanceOf(0x000000000000000000000000000000000000dEaD), hook.DEAD_SHARES());
        assertEq(hook.totalSupply(), hook.baseLiquidity());
    }

    function test_depositThenWithdrawReturnsPrincipal() public {
        deal(Currency.unwrap(currency0), alice, 10e18);
        deal(Currency.unwrap(currency1), alice, 10e18);
        vm.startPrank(alice);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(_addParams(10e18, 10e18));
        uint256 shares = hook.balanceOf(alice);
        hook.removeLiquidity(_removeParams(shares));
        vm.stopPrank();

        assertEq(hook.balanceOf(alice), 0);
        // Rounding favours the vault by at most a few wei.
        assertApproxEqAbs(currency0.balanceOf(alice), 10e18, 3);
        assertApproxEqAbs(currency1.balanceOf(alice), 10e18, 3);
        assertLe(currency0.balanceOf(alice), 10e18);
        assertLe(currency1.balanceOf(alice), 10e18);
    }

    function test_feesStayInVault() public {
        _swapBoth(TickMath.getSqrtPriceAtTick(900));
        _swapBoth(TickMath.getSqrtPriceAtTick(-300));
        assertEq(currency0.balanceOf(address(hook)), 0);

        // Touching the base position (any deposit) collects its fees: they must land in the hook.
        uint256 before0 = currency0.balanceOfSelf();
        _deposit(address(this), 1e18, 1e18);
        assertGt(currency0.balanceOf(address(hook)), 0);
        assertGt(currency1.balanceOf(address(hook)), 0);
        assertLe(before0 - currency0.balanceOfSelf(), 1e18); // depositor paid principal, received no fees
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

    function _deposit(address from, uint256 amount0, uint256 amount1) internal {
        vm.prank(from);
        hook.addLiquidity(_addParams(amount0, amount1));
    }

    function _addParams(uint256 amount0, uint256 amount1)
        internal
        pure
        returns (BaseCustomAccounting.AddLiquidityParams memory)
    {
        return BaseCustomAccounting.AddLiquidityParams(amount0, amount1, 0, 0, DEADLINE, 0, 0, bytes32(0));
    }

    function _removeParams(uint256 shares) internal pure returns (BaseCustomAccounting.RemoveLiquidityParams memory) {
        return BaseCustomAccounting.RemoveLiquidityParams(shares, 0, 0, DEADLINE, 0, 0, bytes32(0));
    }

    function _addTwinLiquidity(int24 lower, int24 upper, uint128 liquidity, bytes32 salt) internal {
        modifyLiquidityRouter.modifyLiquidity(
            twin, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), ZERO_BYTES
        );
    }
}
