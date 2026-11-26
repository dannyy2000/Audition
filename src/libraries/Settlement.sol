// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {GhostMath} from "./GhostMath.sol";

/// @title Settlement
/// @notice The money rules of Audition, as pure functions (README §5):
///
///   Bond     = AUM x max(b_min, (z - k) x sigma)
///   Slash    = min(Bond, max(0, -excess - k x sigma x AUM))        paid to depositors
///   Fee      = phi x positive excess, only above the high-water mark
///
/// sigma is the manager's per-period excess-return volatility, measured in its audition. All fractions are WAD
/// (1e18 = 100%); values are in token1.
library Settlement {
    uint256 internal constant WAD = 1e18;

    struct Params {
        uint256 zWad; // coverage level, e.g. 2.33e18 (~99%)
        uint256 kWad; // tolerance band in sigma units, e.g. 0.67e18
        uint256 bMinWad; // bond floor as a fraction of AUM, e.g. 0.02e18
        uint256 feeWad; // performance fee phi, e.g. 0.2e18
    }

    /// @notice Bond as a fraction of AUM: max(b_min, (z - k) x sigma).
    function bondFractionWad(Params memory p, uint256 sigmaWad) internal pure returns (uint256) {
        uint256 cover = p.zWad > p.kWad ? FullMath.mulDiv(p.zWad - p.kWad, sigmaWad, WAD) : 0;
        return Math.max(p.bMinWad, cover);
    }

    function bondSize(Params memory p, uint256 aum, uint256 sigmaWad) internal pure returns (uint256) {
        return FullMath.mulDiv(aum, bondFractionWad(p, sigmaWad), WAD);
    }

    /// @notice How much of a shortfall is slashed: everything beyond the tolerance band k x sigma x AUM, at most
    /// the whole bond. Normal noise (inside the band) costs the manager nothing.
    function slashAmount(Params memory p, uint256 bond, uint256 shortfall, uint256 sigmaWad, uint256 aum)
        internal
        pure
        returns (uint256)
    {
        uint256 tolerance = FullMath.mulDiv(FullMath.mulDiv(p.kWad, sigmaWad, WAD), aum, WAD);
        if (shortfall <= tolerance) return 0;
        return Math.min(bond, shortfall - tolerance);
    }

    /// @notice Performance fee: phi x the excess over the benchmark, counted only for the part of the gain that
    /// lifts the share price above its high-water mark (`gainAboveHighWaterMark`, in value).
    function feeValue(Params memory p, uint256 excess, uint256 gainAboveHighWaterMark)
        internal
        pure
        returns (uint256)
    {
        return FullMath.mulDiv(p.feeWad, Math.min(excess, gainAboveHighWaterMark), WAD);
    }

    /// @notice Shares to mint so the fee recipient owns `fee` of value: fee x supply / (nav - fee).
    /// (The usual dilution formula: after minting, price per share falls by exactly fee / supply.)
    function feeShares(uint256 fee, uint256 nav, uint256 supply) internal pure returns (uint256) {
        if (fee == 0 || fee >= nav) return 0;
        return FullMath.mulDiv(fee, supply, nav - fee);
    }

    /// @notice Per-period sigma from an audition's daily scores: sd(daily) x sqrt(days per period).
    /// sd = sqrt((n x S2 - S1^2) / (n x (n - 1))), with S1 = sum of d (WAD) and S2 = sum of d^2 (WAD^2).
    function periodSigmaWad(uint256 n, int256 sumWad, uint256 sumSqWad2, uint256 daysPerPeriod)
        internal
        pure
        returns (uint256)
    {
        if (n < 2) return 0;
        uint256 s1 = uint256(sumWad >= 0 ? sumWad : -sumWad);
        uint256 nS2 = n * sumSqWad2;
        uint256 s1Sq = s1 * s1;
        if (nS2 <= s1Sq) return 0;
        uint256 dailySd = Math.sqrt((nS2 - s1Sq) / (n * (n - 1)));
        return FullMath.mulDiv(dailySd, Math.sqrt(daysPerPeriod * WAD * WAD), WAD);
    }

    /// @notice Return, in WAD, of a passive full-range position between two settlements: its value change from
    /// price `tick0` to `tick1`, plus the fees one unit of its liquidity earned (the pool's fee growth deltas,
    /// exact because a full-range position is always in range). Fees are valued at the end price.
    function benchmarkReturnWad(int24 tick0, int24 tick1, uint256 growthDelta0, uint256 growthDelta1, int24 spacing)
        internal
        pure
        returns (int256)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(spacing));
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(spacing));
        uint160 sqrt0 = TickMath.getSqrtPriceAtTick(tick0);
        uint160 sqrt1 = TickMath.getSqrtPriceAtTick(tick1);
        uint256 start = GhostMath.valuePerLiquidityX96(sqrt0, sqrtA, sqrtB);
        uint256 end = GhostMath.valuePerLiquidityX96(sqrt1, sqrtA, sqrtB);
        // Fee value per unit of liquidity, scaled by 2^96 like the values above.
        end += FullMath.mulDiv(FullMath.mulDiv(growthDelta0, sqrt1, FixedPoint128.Q128), sqrt1, FixedPoint96.Q96);
        end += FullMath.mulDiv(growthDelta1, FixedPoint96.Q96, FixedPoint128.Q128);
        return int256(FullMath.mulDiv(end, WAD, start)) - int256(WAD);
    }
}
