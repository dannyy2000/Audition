// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

/// @title GhostMath
/// @notice Pure maths for scoring ghost positions: pretend liquidity ranges that hold no tokens.
///
/// A ghost is scored as if it were a small extra LP in the pool:
/// - its value is what a real position with the same liquidity and range would be worth at a price (the TWAP);
/// - its fees are its liquidity times the pool's fee growth inside its range.
///
/// Why the fee part is exact: in every swap step v4 adds `feeAmount / liquidity` to `feeGrowthGlobal`
/// (Pool.sol, "update global fee tracker"). The fee is proportional to `liquidity * price movement`, so the
/// liquidity cancels. Fee growth is a meter of "fee earned per unit of liquidity", driven only by the price path.
///
/// All values are in token1 units. Prices are sqrt prices in Q64.96, as in v4.
library GhostMath {
    /// @dev The range is empty or inverted.
    error InvalidRange();

    /// @notice Value, in token1, of one unit of liquidity in [sqrtA, sqrtB] at price sqrtP, scaled by 2^96.
    /// @dev With p the price and a, b the range bounds (all as sqrt prices):
    ///   p <= a (all token0):  L * p^2 * (b - a) / (a * b)
    ///   a < p < b (mixed):    L * (2p - a - p^2 / b)
    ///   p >= b (all token1):  L * (b - a)
    /// These follow from the standard amount formulas amount0 = L(b - p)/(p b), amount1 = L(p - a),
    /// valued as amount0 * price + amount1, and they agree at the boundaries.
    function valuePerLiquidityX96(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB) internal pure returns (uint256) {
        if (sqrtA >= sqrtB) revert InvalidRange();
        if (sqrtP <= sqrtA) {
            return FullMath.mulDiv(FullMath.mulDiv(sqrtP, sqrtP, sqrtA), sqrtB - sqrtA, sqrtB);
        }
        if (sqrtP >= sqrtB) {
            return sqrtB - sqrtA;
        }
        return 2 * uint256(sqrtP) - sqrtA - FullMath.mulDiv(sqrtP, sqrtP, sqrtB);
    }

    /// @notice Value, in token1, of `liquidity` in [sqrtA, sqrtB] at price sqrtP. Rounds down.
    function valueOf(uint128 liquidity, uint160 sqrtP, uint160 sqrtA, uint160 sqrtB) internal pure returns (uint256) {
        return FullMath.mulDiv(liquidity, valuePerLiquidityX96(sqrtP, sqrtA, sqrtB), FixedPoint96.Q96);
    }

    /// @notice Liquidity that `value` (in token1) buys in [sqrtA, sqrtB] at price sqrtP. Rounds down.
    /// @dev Used to give every ghost the same starting capital, whatever its range.
    function liquidityFor(uint256 value, uint160 sqrtP, uint160 sqrtA, uint160 sqrtB) internal pure returns (uint128) {
        uint256 l = FullMath.mulDiv(value, FixedPoint96.Q96, valuePerLiquidityX96(sqrtP, sqrtA, sqrtB));
        return l > type(uint128).max ? type(uint128).max : uint128(l);
    }

    /// @notice Token amounts held by `liquidity` in [sqrtA, sqrtB] at price sqrtP. Rounds down.
    function amountsOf(uint128 liquidity, uint160 sqrtP, uint160 sqrtA, uint160 sqrtB)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (sqrtA >= sqrtB) revert InvalidRange();
        if (sqrtP <= sqrtA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, false);
        } else if (sqrtP >= sqrtB) {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, false);
        } else {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtP, sqrtB, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtP, liquidity, false);
        }
    }

    /// @notice Value, in token1, of token amounts at price sqrtP. Rounds down.
    function valueOfAmounts(uint256 amount0, uint256 amount1, uint160 sqrtP) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtP, FixedPoint96.Q96), sqrtP, FixedPoint96.Q96) + amount1;
    }

    /// @notice Fee growth per unit of liquidity inside [tickLower, tickUpper].
    /// @dev Same formula v4 uses for real positions (Pool.getFeeGrowthInside), applied to the hook's own
    /// snapshots. `outside` values are fee growth on the far side of each boundary tick. Subtraction wraps on
    /// purpose: only differences between two reads are meaningful, exactly as in v4.
    function feeGrowthInside(
        int24 tickCurrent,
        int24 tickLower,
        int24 tickUpper,
        uint256 global0,
        uint256 global1,
        uint256 lowerOutside0,
        uint256 lowerOutside1,
        uint256 upperOutside0,
        uint256 upperOutside1
    ) internal pure returns (uint256 inside0, uint256 inside1) {
        unchecked {
            if (tickCurrent < tickLower) {
                inside0 = lowerOutside0 - upperOutside0;
                inside1 = lowerOutside1 - upperOutside1;
            } else if (tickCurrent >= tickUpper) {
                inside0 = upperOutside0 - lowerOutside0;
                inside1 = upperOutside1 - lowerOutside1;
            } else {
                inside0 = global0 - lowerOutside0 - upperOutside0;
                inside1 = global1 - lowerOutside1 - upperOutside1;
            }
        }
    }

    /// @notice Fees earned by `liquidity` given the change in fee growth inside its range. Rounds down.
    function feesOf(uint128 liquidity, uint256 insideDelta0, uint256 insideDelta1)
        internal
        pure
        returns (uint256 fee0, uint256 fee1)
    {
        fee0 = FullMath.mulDiv(insideDelta0, liquidity, FixedPoint128.Q128);
        fee1 = FullMath.mulDiv(insideDelta1, liquidity, FixedPoint128.Q128);
    }
}
