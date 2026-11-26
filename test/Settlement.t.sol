// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Settlement} from "../src/libraries/Settlement.sol";

/// @notice The bond, slash and fee rules, checked against the worked example in README §5:
/// $1,000,000 AUM, sigma = 1.5% per month, z = 2.33, k = 0.67, b_min = 2%, phi = 20%.
contract SettlementTest is Test {
    Settlement.Params p = Settlement.Params({zWad: 2.33e18, kWad: 0.67e18, bMinWad: 0.02e18, feeWad: 0.2e18});
    uint256 constant AUM = 1_000_000e18;
    uint256 constant SIGMA = 0.015e18;

    /// README: "Bond = (2.33 - 0.67) x 1.5% ~ 2.5% -> $25,000". Exactly 2.49%: $24,900.
    function test_readme_bond() public view {
        assertEq(Settlement.bondSize(p, AUM, SIGMA), 24_900e18);
    }

    /// README: "A month trailing the benchmark by $20,000 -> $10,000 slashed". The tolerance band is
    /// 0.67 x 1.5% x $1M = $10,050, so exactly $9,950 is slashed.
    function test_readme_slash() public view {
        uint256 bond = Settlement.bondSize(p, AUM, SIGMA);
        assertEq(Settlement.slashAmount(p, bond, 20_000e18, SIGMA, AUM), 9_950e18);
    }

    /// README: "A month beating it by $12,000 -> $2,400 fee".
    function test_readme_fee() public view {
        assertEq(Settlement.feeValue(p, 12_000e18, type(uint256).max), 2_400e18);
    }

    /// Normal noise inside the tolerance band is never slashed.
    function test_noSlashInsideTolerance() public view {
        assertEq(Settlement.slashAmount(p, 24_900e18, 10_050e18, SIGMA, AUM), 0);
    }

    /// A disastrous period can take at most the whole bond.
    function test_slashCappedAtBond() public view {
        assertEq(Settlement.slashAmount(p, 24_900e18, 500_000e18, SIGMA, AUM), 24_900e18);
    }

    /// A manager reporting tiny volatility still posts the floor: 2% of AUM.
    function test_bondFloor() public view {
        assertEq(Settlement.bondSize(p, AUM, 0.0001e18), 20_000e18);
    }

    /// Recovering a drawdown back to the high-water mark pays no fee.
    function test_noFeeBelowHighWaterMark() public view {
        assertEq(Settlement.feeValue(p, 12_000e18, 0), 0);
        assertEq(Settlement.feeValue(p, 12_000e18, 5_000e18), 1_000e18); // only the part above the mark
    }

    /// After minting fee shares, the fee recipient owns exactly `fee` of value.
    function testFuzz_feeSharesWorthTheFee(uint256 fee, uint256 nav, uint256 supply) public pure {
        nav = bound(nav, 1e18, 1e30);
        supply = bound(supply, 1e18, 1e30);
        fee = bound(fee, 0, nav / 2);
        uint256 shares = Settlement.feeShares(fee, nav, supply);
        uint256 worth = shares * nav / (supply + shares);
        assertApproxEqAbs(worth, fee, nav / supply + 2);
    }

    /// sigma from daily scores: 30 days alternating +1% and -1% has a daily sd of ~1.017%; over a 30-day period,
    /// times sqrt(30).
    function test_periodSigmaFromDailyScores() public pure {
        uint256 n = 30;
        int256 sum = 0;
        uint256 sumSq = n * 0.01e18 * 0.01e18;
        uint256 daily = Settlement.periodSigmaWad(n, sum, sumSq, 1);
        assertApproxEqRel(daily, 0.010170952554e18, 1e9); // sqrt(30/29) x 1%
        uint256 monthly = Settlement.periodSigmaWad(n, sum, sumSq, 30);
        assertApproxEqRel(monthly, daily * 5477225575 / 1e9, 1e9); // x sqrt(30)
    }

    /// The benchmark with no price change and no fees returns exactly zero; fees alone give a positive return;
    /// a price change gives the full-range value change (sqrt of the price ratio, minus 1).
    function test_benchmarkReturn() public pure {
        assertEq(Settlement.benchmarkReturnWad(0, 0, 0, 0, 60), 0);
        assertGt(Settlement.benchmarkReturnWad(0, 0, 1e30, 1e30, 60), 0);
        // Price up 10% (tick ~953): full-range value scales with sqrt(price): +4.88%.
        int256 r = Settlement.benchmarkReturnWad(0, 953, 0, 0, 60);
        assertApproxEqRel(uint256(r), 0.0488e18, 0.01e18);
    }
}
