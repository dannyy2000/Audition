// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {GhostMath} from "../src/libraries/GhostMath.sol";

/// @notice GhostMath checked against real v4 positions: a ghost with the same liquidity and range as a real
/// position must hold the same tokens, be worth the same, and earn the same fees.
contract GhostMathTest is Test, Deployers {
    using StateLibrary for *;

    int24 constant FULL_LOWER = -887220; // full range for tick spacing 60
    int24 constant FULL_UPPER = 887220;
    uint128 constant BASE_LIQUIDITY = 1e18;

    PoolId id;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        (key, id) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        _addLiquidity(key, FULL_LOWER, FULL_UPPER, BASE_LIQUIDITY, 0);
    }

    // ---------------------------------------------------------------
    // Value: a ghost holds the same tokens as a real position
    // ---------------------------------------------------------------

    /// Price (tick 0) inside the range: the position holds both tokens.
    function test_amountsMatchRealPosition_inRange() public {
        _assertAmountsMatchReal(-600, 1200, 3e18);
    }

    /// Price below the range: the position is all token0.
    function test_amountsMatchRealPosition_belowRange() public {
        _assertAmountsMatchReal(600, 1200, 3e18);
    }

    /// Price above the range: the position is all token1.
    function test_amountsMatchRealPosition_aboveRange() public {
        _assertAmountsMatchReal(-1200, -600, 3e18);
    }

    /// The closed-form value per unit of liquidity equals valuing the token amounts directly.
    function testFuzz_valueMatchesAmounts(int24 tickP, int24 tickA, int24 width, uint128 liquidity) public pure {
        tickA = int24(bound(tickA, -200_000, 200_000));
        width = int24(bound(width, 1, 100_000));
        tickP = int24(bound(tickP, -300_000, 300_000));
        liquidity = uint128(bound(liquidity, 1e6, 1e30));
        (uint160 p, uint160 a, uint160 b) = _sqrt(tickP, tickA, tickA + width);

        uint256 direct = GhostMath.valueOf(liquidity, p, a, b);
        (uint256 amount0, uint256 amount1) = GhostMath.amountsOf(liquidity, p, a, b);
        uint256 viaAmounts = GhostMath.valueOfAmounts(amount0, amount1, p);

        // Both paths round down, in different places:
        // - the closed form rounds the per-liquidity value by up to 2 units of 2^-96, multiplied by `liquidity`;
        // - the amounts path rounds each token amount by up to 1 wei (1 wei of token0 is worth the price), and
        //   valueOfAmounts rounds once after multiplying by the sqrt price (up to sqrt price more).
        uint256 price = uint256(p) * p / FixedPoint96.Q96 / FixedPoint96.Q96;
        uint256 sqrtPrice = uint256(p) / FixedPoint96.Q96;
        uint256 tolerance = 2 * uint256(liquidity) / FixedPoint96.Q96 + price + sqrtPrice + 4;
        assertApproxEqAbs(direct, viaAmounts, tolerance);
    }

    /// Sizing then valuing returns the starting capital (never more, at most one liquidity unit less).
    function testFuzz_liquidityForRoundTrip(int24 tickP, int24 tickA, int24 width, uint256 value) public pure {
        tickA = int24(bound(tickA, -200_000, 200_000));
        width = int24(bound(width, 60, 100_000));
        tickP = int24(bound(tickP, -300_000, 300_000));
        value = bound(value, 1e6, 1e30);
        (uint160 p, uint160 a, uint160 b) = _sqrt(tickP, tickA, tickA + width);

        uint128 liquidity = GhostMath.liquidityFor(value, p, a, b);
        vm.assume(liquidity < type(uint128).max);
        uint256 back = GhostMath.valueOf(liquidity, p, a, b);

        assertLe(back, value);
        uint256 onePerLiquidity = GhostMath.valuePerLiquidityX96(p, a, b) / FixedPoint96.Q96 + 2;
        assertApproxEqAbs(back, value, onePerLiquidity);
    }

    // ---------------------------------------------------------------
    // Fees: the fee meter depends on the price path, not on liquidity
    // ---------------------------------------------------------------

    /// Two pools, 70x different liquidity, same price move: fee growth per unit of liquidity is the same.
    function test_feeGrowthIndependentOfLiquidity() public {
        // Same fee and tick spacing needs a distinct pool key, so use a second token pair.
        (Currency c0, Currency c1) = deployMintAndApprove2Currencies();
        (PoolKey memory deep, PoolId deepId) = initPool(c0, c1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        _addLiquidity(deep, FULL_LOWER, FULL_UPPER, 70 * BASE_LIQUIDITY, 0);

        uint160 target = TickMath.getSqrtPriceAtTick(900);
        _swapTo(key, target);
        _swapTo(deep, target);

        (, uint256 shallowGrowth) = manager.getFeeGrowthGlobals(id);
        (, uint256 deepGrowth) = manager.getFeeGrowthGlobals(deepId);
        assertGt(shallowGrowth, 0);
        assertApproxEqRel(shallowGrowth, deepGrowth, 1e9); // equal to 1 part in a billion
    }

    /// A ghost and a real position with the same range and liquidity earn the same fees, through swaps that
    /// cross both range boundaries in both directions.
    function test_ghostFeesEqualRealFees() public {
        int24 lower = -600;
        int24 upper = 600;
        uint128 liquidity = 5e18;
        bytes32 salt = bytes32(uint256(7));
        _addLiquidity(key, lower, upper, liquidity, salt);
        (uint256 start0, uint256 start1) = _ghostInside(lower, upper);

        _swapTo(key, TickMath.getSqrtPriceAtTick(1500)); // up through the upper bound
        _swapTo(key, TickMath.getSqrtPriceAtTick(-900)); // down through both bounds
        _swapTo(key, TickMath.getSqrtPriceAtTick(300)); //  back inside

        // GhostMath's inside formula on v4's own snapshots equals v4's answer.
        (uint256 in0, uint256 in1) = _ghostInside(lower, upper);
        (uint256 v4In0, uint256 v4In1) = manager.getFeeGrowthInside(id, lower, upper);
        assertEq(in0, v4In0);
        assertEq(in1, v4In1);

        // The ghost's fees equal what the real position collects.
        (uint256 ghostFee0, uint256 ghostFee1) = GhostMath.feesOf(liquidity, in0 - start0, in1 - start1);
        (uint256 real0, uint256 real1) = _collect(lower, upper, salt);
        assertGt(ghostFee0, 0);
        assertGt(ghostFee1, 0);
        assertEq(ghostFee0, real0);
        assertEq(ghostFee1, real1);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _assertAmountsMatchReal(int24 lower, int24 upper, uint128 liquidity) internal {
        uint256 b0 = currency0.balanceOfSelf();
        uint256 b1 = currency1.balanceOfSelf();
        _addLiquidity(key, lower, upper, liquidity, bytes32(uint256(1)));
        uint256 paid0 = b0 - currency0.balanceOfSelf();
        uint256 paid1 = b1 - currency1.balanceOfSelf();

        (uint160 p,,,) = manager.getSlot0(id);
        (uint160 sp, uint160 a, uint160 b) = (p, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper));
        (uint256 ghost0, uint256 ghost1) = GhostMath.amountsOf(liquidity, sp, a, b);

        // v4 rounds deposits up and GhostMath rounds down: they differ by at most 1 wei per token.
        assertApproxEqAbs(ghost0, paid0, 1);
        assertApproxEqAbs(ghost1, paid1, 1);
        assertLe(ghost0, paid0);
        assertLe(ghost1, paid1);
        assertApproxEqAbs(GhostMath.valueOf(liquidity, sp, a, b), GhostMath.valueOfAmounts(paid0, paid1, sp), 3);
    }

    function _ghostInside(int24 lower, int24 upper) internal view returns (uint256, uint256) {
        (, int24 tick,,) = manager.getSlot0(id);
        (uint256 g0, uint256 g1) = manager.getFeeGrowthGlobals(id);
        (uint256 lo0, uint256 lo1) = manager.getTickFeeGrowthOutside(id, lower);
        (uint256 up0, uint256 up1) = manager.getTickFeeGrowthOutside(id, upper);
        return GhostMath.feeGrowthInside(tick, lower, upper, g0, g1, lo0, lo1, up0, up1);
    }

    function _collect(int24 lower, int24 upper, bytes32 salt) internal returns (uint256 fee0, uint256 fee1) {
        uint256 b0 = currency0.balanceOfSelf();
        uint256 b1 = currency1.balanceOfSelf();
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, 0, salt), ZERO_BYTES);
        fee0 = currency0.balanceOfSelf() - b0;
        fee1 = currency1.balanceOfSelf() - b1;
    }

    function _addLiquidity(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity, bytes32 salt) internal {
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), ZERO_BYTES
        );
    }

    function _swapTo(PoolKey memory k, uint160 target) internal {
        (uint160 p,,,) = manager.getSlot0(k.toId());
        bool zeroForOne = target < p;
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        (p,,,) = manager.getSlot0(k.toId());
        assertEq(p, target);
    }

    function _sqrt(int24 tickP, int24 tickA, int24 tickB) internal pure returns (uint160, uint160, uint160) {
        return
            (TickMath.getSqrtPriceAtTick(tickP), TickMath.getSqrtPriceAtTick(tickA), TickMath.getSqrtPriceAtTick(tickB));
    }
}
