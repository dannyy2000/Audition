// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AuditionVault} from "../src/AuditionVault.sol";
import {BondManager} from "../src/BondManager.sol";
import {ContestRegistry} from "../src/ContestRegistry.sol";
import {Settlement} from "../src/libraries/Settlement.sol";
import {AuditionSetup} from "./utils/AuditionSetup.sol";

/// @notice Promotion -> bond -> live management -> settlement against the passive benchmark.
///
/// The registry's promotion is stubbed here (it is tested end to end in ContestRegistry.t.sol): it reports a
/// promoted challenger with a given audition record, from which the bond is sized.
contract BondSettlementTest is AuditionSetup {
    using StateLibrary for IPoolManager;

    ContestRegistry registry;
    BondManager bonds;
    address mgr = makeAddr("manager");
    address mgr2 = makeAddr("manager2");

    Settlement.Params params = Settlement.Params({zWad: 2.33e18, kWad: 1.28e18, bMinWad: 0.02e18, feeWad: 0.2e18});

    function _governor() internal override returns (address) {
        registry = new ContestRegistry(hook, _seasonConfig());
        bonds = new BondManager(registry, IERC20(Currency.unwrap(currency1)), params, 7, 3 days);
        return address(bonds);
    }

    function _seasonConfig() internal view returns (ContestRegistry.Config memory) {
        uint256[] memory checkpoints = new uint256[](1);
        uint256[] memory bars = new uint256[](1);
        (checkpoints[0], bars[0]) = (2, 1e18);
        return ContestRegistry.Config({
            slots: 1,
            startEpoch: 1,
            epochsPerDay: 24,
            capital: 1e18,
            entryStake: 0,
            minWidth: 1200,
            liquidityCapWad: 0.5e18,
            minDailySdWad: 0,
            checkpointDays: checkpoints,
            barsWad: bars
        });
    }

    function _afterVault() internal override {
        bonds.setVault(vault);
    }

    function setUp() public {
        _deployAudition(600, 3600, 100e18, 100e18);
        hook.increaseObservationCardinalityNext(1000);
        _fund(mgr, 1000e18);
        _fund(mgr2, 1000e18);
        _approveBonds(mgr);
        _approveBonds(mgr2);
        _trade(0); // oracle history so the TWAP is meaningful
    }

    // ---------------------------------------------------------------
    // Bond
    // ---------------------------------------------------------------

    /// The bond is sized from the challenger's own audition: sigma of its daily scores, scaled to the period.
    function test_bondSizedFromAuditionRecord() public {
        _promote(mgr, 0.001e18); // 0.1% daily sd
        uint256 before = currency1.balanceOf(mgr);
        (uint256 quoted, uint256 quotedSigma, uint256 nav) = bonds.requiredBond();
        vm.prank(mgr);
        uint256 amount = bonds.postBond();

        uint256 sigma = bonds.sigmaWad();
        // Sample sd of the 20 stubbed days is 0.1% x sqrt(20/19); scaled to a 7-day period by sqrt(7).
        assertApproxEqRel(sigma, 0.001e18 * 2714484 / 1e6, 0.001e18);
        assertEq(sigma, quotedSigma);
        assertEq(amount, quoted, "posted what was quoted");
        assertEq(amount, Settlement.bondSize(params, nav, sigma));
        assertEq(before - currency1.balanceOf(mgr), amount);
        assertEq(vault.manager(), mgr);
        console2.log("AUM (token1):", nav / 1e15, "e-3");
        console2.log("bond (token1):", amount / 1e15, "e-3");
    }

    function test_onlyPromotedCanPostBond() public {
        _promote(mgr, 0.001e18);
        vm.prank(mgr2);
        vm.expectRevert(BondManager.NotPromoted.selector);
        bonds.postBond();
    }

    // ---------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------

    /// The manager concentrates around tick 0, then the price trends far out of range: the vault trails the
    /// passive benchmark by more than the tolerance band, and the excess loss is paid from the bond to the vault.
    function test_underperformanceIsSlashedToDepositors() public {
        _appoint(mgr, 0.001e18);
        vm.prank(mgr);
        vault.rebalance(-600, 600);

        for (uint256 i = 1; i <= 12; i++) {
            _trade(int24(int256(i * 250))); // steady uptrend to tick 3000
        }
        _warpPastPeriod();
        uint256 bondBefore = bonds.bond();
        uint256 vaultQuoteBefore = currency1.balanceOf(address(vault));

        vm.recordLogs();
        vault.settle();
        (int256 vaultReturn, int256 benchReturn, int256 excess, uint256 fee, uint256 slashed) = _settledEvent();

        console2.log("vault return (bps):    ", vaultReturn / 1e14);
        console2.log("benchmark return (bps):", benchReturn / 1e14);
        console2.log("slashed (e-3):         ", slashed / 1e15);
        assertLt(vaultReturn, benchReturn, "concentrated vault trails the benchmark in a trend");
        assertLt(excess, 0);
        assertEq(fee, 0);
        assertGt(slashed, 0, "loss beyond tolerance is slashed");
        assertEq(bonds.bond(), bondBefore - slashed);
        // The slash lands in the vault (any collected fees add to it too).
        assertGe(currency1.balanceOf(address(vault)), vaultQuoteBefore + slashed);
    }

    /// The manager concentrates around tick 0 and the market stays range-bound: fees beat the benchmark, the
    /// manager earns 20% of the excess as new shares, and the high-water mark rises.
    function test_outperformancePaysFeeAboveHighWaterMark() public {
        _appoint(mgr, 0.001e18);
        vm.prank(mgr);
        vault.rebalance(-600, 600);

        for (uint256 i; i < 20; i++) {
            _trade(i % 2 == 0 ? int24(400) : int24(-400));
        }
        _trade(0);
        _warpPastPeriod();
        uint256 markBefore = vault.highWaterMarkWad();

        vm.recordLogs();
        vault.settle();
        (int256 vaultReturn, int256 benchReturn, int256 excess, uint256 fee, uint256 slashed) = _settledEvent();

        console2.log("vault return (bps):    ", vaultReturn / 1e14);
        console2.log("benchmark return (bps):", benchReturn / 1e14);
        console2.log("fee (e-6):             ", fee / 1e12);
        assertGt(vaultReturn, benchReturn, "concentrated vault beats the benchmark in a range");
        assertGt(excess, 0);
        assertEq(slashed, 0);
        assertApproxEqRel(fee, uint256(excess) / 5, 0.0001e18, "fee = 20% of the excess");
        assertGt(vault.balanceOf(mgr), 0, "fee paid as shares");
        assertGt(vault.highWaterMarkWad(), markBefore);
    }

    /// After the share price falls, a period that beats the benchmark but stays below the high-water mark earns no
    /// fee: managers are not paid for recovering their own losses.
    function test_noFeeBelowHighWaterMark() public {
        _appoint(mgr, 0.001e18);
        vm.prank(mgr);
        vault.rebalance(-600, 600);

        // Period 1: the price falls ~21% and stays there, so the share price (valued in token1) drops.
        for (uint256 i = 1; i <= 6; i++) {
            _trade(-int24(int256(i * 400)));
        }
        _warpPastPeriod();
        vault.settle();
        uint256 mark = vault.highWaterMarkWad();
        (uint256 ppsAfterDrop,,,,,) = vault.lastSettlement();
        assertLt(ppsAfterDrop, mark, "share price below the mark");

        // Period 2: the manager concentrates around the new price and the market ranges: it beats the benchmark.
        vm.prank(mgr);
        vault.rebalance(-3000, -1800);
        for (uint256 i; i < 20; i++) {
            _trade(i % 2 == 0 ? int24(-2200) : int24(-2600));
        }
        _trade(-2400);
        _warpPastPeriod();
        vm.recordLogs();
        vault.settle();
        (,, int256 excess, uint256 fee,) = _settledEvent();
        (uint256 pps,,,,,) = vault.lastSettlement();

        assertGt(excess, 0, "beat the benchmark");
        assertLt(pps, mark, "still below the mark");
        assertEq(fee, 0, "no fee below the high-water mark");
        assertEq(vault.highWaterMarkWad(), mark, "mark unchanged");
    }

    /// A manager that fell behind the benchmark earns no fee for a later good period until its cumulative lead
    /// since appointment is back above its best: lucky weeks cannot be cashed while losing weeks are forgotten.
    function test_noFeeUntilLeadOverBenchmarkRecovered() public {
        _appoint(mgr, 0.001e18);
        vm.prank(mgr);
        vault.rebalance(-600, 600);

        // Period 1: steady uptrend; the concentrated vault trails the benchmark (partly repaid by the slash).
        for (uint256 i = 1; i <= 12; i++) {
            _trade(int24(int256(i * 250)));
        }
        _warpPastPeriod();
        vault.settle();
        int256 behind = vault.cumulativeExcessWad();
        assertLt(behind, 0, "behind the benchmark after the slash credit");
        assertEq(vault.excessMarkWad(), 0);
        uint256 markAfterTrend = vault.highWaterMarkWad();

        // Period 2: after the trend the vault holds mostly token1, so (swapless) it concentrates just below the
        // price, where token1 alone can fund the range; the market ranges inside it. The vault beats the benchmark
        // and its share price makes a new high, but the cumulative lead is still negative.
        vm.prank(mgr);
        vault.rebalance(2400, 3060);
        for (uint256 i; i < 40; i++) {
            _trade(i % 2 == 0 ? int24(2500) : int24(2950));
        }
        _trade(3000);
        _warpPastPeriod();
        uint256 sharesBefore = vault.balanceOf(mgr);
        vm.recordLogs();
        vault.settle();
        (int256 vaultReturn, int256 benchReturn, int256 excess, uint256 fee,) = _settledEvent();
        (uint256 pps,,,,,) = vault.lastSettlement();
        console2.log("period 2 vault return (bps):    ", vaultReturn / 1e14);
        console2.log("period 2 benchmark return (bps):", benchReturn / 1e14);
        console2.log("managed liquidity:", vault.managedLiquidity());
        console2.log("base liquidity:", vault.baseLiquidity());

        assertGt(excess, 0, "beat the benchmark this period");
        assertGt(pps, markAfterTrend, "share price at a new high: the old rule alone would have paid a fee");
        assertLt(vault.cumulativeExcessWad(), 0, "still behind since appointment");
        assertGt(vault.cumulativeExcessWad(), behind, "but catching up");
        assertEq(fee, 0, "no fee until the lead is recovered");
        assertEq(vault.balanceOf(mgr), sharesBefore);
    }

    /// A new manager starts with a clean record against the benchmark.
    function test_newManagerStartsFromZeroLead() public {
        _appoint(mgr, 0.001e18);
        vm.prank(mgr);
        vault.rebalance(-600, 600);
        for (uint256 i = 1; i <= 12; i++) {
            _trade(int24(int256(i * 250)));
        }
        _warpPastPeriod();
        vault.settle();
        assertLt(vault.cumulativeExcessWad(), 0);

        _appoint(mgr2, 0.001e18);
        assertEq(vault.cumulativeExcessWad(), 0);
        assertEq(vault.excessMarkWad(), 0);
    }

    // ---------------------------------------------------------------
    // Capacity, replacement and new seasons
    // ---------------------------------------------------------------

    /// A bond covers a vault of a given size: Bond / max(b_min, (z - k) sigma). Once the vault is at capacity, new
    /// deposits are refused (depositors would be under-insured); withdrawals always work.
    function test_capacityLimitsDeposits() public {
        assertEq(bonds.capacity(), type(uint256).max, "no manager: no limit");
        _appoint(mgr, 0.001e18);
        // Tiny audition sigma, so the 2% floor sets the bond: capacity = bond / 2% = the vault's value at bonding.
        assertApproxEqRel(bonds.capacity(), bonds.bond() * 50, 1e9);

        address late = makeAddr("late");
        _fund(late, 1000e18);
        vm.prank(late);
        vm.expectPartialRevert(AuditionVault.OverCapacity.selector);
        vault.deposit(10e18, 10e18, 0);

        uint256 shares = vault.balanceOf(address(this));
        vault.withdraw(shares / 10, 0, 0); // withdrawals are never blocked
        vm.prank(late);
        vault.deposit(1e18, 1e18, 0); // back under capacity: allowed again
    }

    /// A manager replaced mid-period is settled first: it can't escape a slash by being replaced. The slash comes
    /// out of its own bond, and only the remainder is released.
    function test_replacementSettlesOutgoingManagerFirst() public {
        _appoint(mgr, 0.001e18);
        uint256 firstBond = bonds.bond();
        vm.prank(mgr);
        vault.rebalance(-600, 600);
        for (uint256 i = 1; i <= 12; i++) {
            _trade(int24(int256(i * 250))); // trend away from the manager's range, well inside the period
        }
        (,,,,, uint64 periodStart) = vault.lastSettlement();
        assertLt(block.timestamp, periodStart + vault.PERIOD(), "mid-period");

        _promote(mgr2, 0.001e18);
        vm.recordLogs();
        vm.prank(mgr2);
        bonds.postBond();
        (,, int256 excess, uint256 fee, uint256 slashed) = _settledEvent();

        assertLt(excess, 0, "outgoing manager trailed the benchmark");
        assertEq(fee, 0);
        assertGt(slashed, 0, "and was slashed on the way out");
        assertEq(bonds.releasable(mgr), firstBond - slashed, "only the remainder is released");
        assertEq(vault.manager(), mgr2);
        assertEq(bonds.manager(), mgr2);
    }

    /// Auditions never stop: once a season has finished, the deployer connects the next one, whose winner can then
    /// replace the manager. Only for the same pool, and only after the current season is over.
    function test_startNextSeason() public {
        ContestRegistry next = new ContestRegistry(hook, _seasonConfig());

        vm.prank(mgr);
        vm.expectRevert(BondManager.NotDeployer.selector);
        bonds.startSeason(next);

        vm.expectRevert(BondManager.SeasonNotOver.selector);
        bonds.startSeason(next);

        // Finish the current season (2 days).
        vm.mockCall(address(registry), abi.encodeWithSelector(registry.daysClosed.selector), abi.encode(uint256(2)));
        address otherHook = makeAddr("otherHook");
        ContestRegistry wrong = ContestRegistry(makeAddr("wrongRegistry"));
        vm.mockCall(address(wrong), abi.encodeWithSelector(registry.hook.selector), abi.encode(otherHook));
        vm.expectRevert(BondManager.WrongHook.selector);
        bonds.startSeason(wrong);

        vm.expectEmit(true, false, false, false, address(bonds));
        emit BondManager.SeasonStarted(address(next));
        bonds.startSeason(next);
        assertEq(address(bonds.registry()), address(next));
    }

    /// Once slashes have used up the whole bond, the manager has nothing at stake: anyone can remove it, and the
    /// vault goes back to passive (no manager, no capacity limit) until a new winner bonds.
    function test_exhaustedBondRemovesManager() public {
        _appoint(mgr, 0.001e18);
        vm.expectRevert(BondManager.BondNotExhausted.selector);
        bonds.removeExhausted();

        vm.prank(mgr);
        vault.rebalance(-600, 600);
        for (uint256 i = 1; i <= 12; i++) {
            _trade(int24(int256(i * 250)));
        }
        _warpPastPeriod();
        vault.settle();
        assertEq(bonds.bond(), 0, "the trend used up the whole bond");

        vm.prank(makeAddr("anyone"));
        bonds.removeExhausted();
        assertEq(vault.manager(), address(0), "vault back to passive");
        assertEq(bonds.manager(), address(0));
        assertEq(bonds.capacity(), type(uint256).max);
        vm.prank(mgr);
        vm.expectRevert(AuditionVault.NotManager.selector);
        vault.rebalance(-1200, 1200);
    }

    function test_settleOncePerPeriod() public {
        _appoint(mgr, 0.001e18);
        vm.expectRevert(AuditionVault.SettlementTooEarly.selector);
        vault.settle();
    }

    /// When a new challenger takes over, the outgoing manager gets its remaining bond back after the delay.
    function test_outgoingManagerBondReleasedAfterDelay() public {
        _appoint(mgr, 0.001e18);
        uint256 firstBond = bonds.bond();
        _promote(mgr2, 0.001e18);
        vm.prank(mgr2);
        bonds.postBond();
        assertEq(vault.manager(), mgr2);
        assertEq(bonds.releasable(mgr), firstBond);

        vm.prank(mgr);
        vm.expectRevert(BondManager.ReleaseTooEarly.selector);
        bonds.releaseBond();

        vm.warp(block.timestamp + 3 days);
        uint256 before = currency1.balanceOf(mgr);
        vm.prank(mgr);
        bonds.releaseBond();
        assertEq(currency1.balanceOf(mgr), before + firstBond);
    }

    function test_onlyVaultCanSlash() public {
        vm.expectRevert(BondManager.NotVault.selector);
        bonds.slash(1e18, 100e18);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// Stub the registry: `who` is promoted with 20 audition days whose daily scores have sd `dailySdWad`.
    function _promote(address who, uint256 dailySdWad) internal {
        uint256 n = 20;
        // Alternating +sd and -sd days: sum 0, sum of squares n x sd^2 (sample sd ~ sd x sqrt(n / (n - 1))).
        vm.mockCall(address(registry), abi.encodeWithSelector(registry.promoted.selector), abi.encode(who));
        vm.mockCall(
            address(registry),
            abi.encodeWithSelector(registry.stats.selector, who),
            abi.encode(n, int256(0), n * dailySdWad * dailySdWad)
        );
    }

    function _appoint(address who, uint256 dailySdWad) internal {
        _promote(who, dailySdWad);
        vm.prank(who);
        bonds.postBond();
    }

    function _approveBonds(address who) internal {
        vm.prank(who);
        MockERC20(Currency.unwrap(currency1)).approve(address(bonds), type(uint256).max);
    }

    /// Move the price to `tick` and hold it for an hour, so the TWAP follows.
    function _trade(int24 tick) internal {
        vm.warp(block.timestamp + 1 hours);
        _swapToTick(tick);
        vm.warp(block.timestamp + 1 hours);
        _swapToTick(tick == 0 ? int24(1) : tick); // a second observation at (about) the same price
    }

    function _warpPastPeriod() internal {
        (,,,,, uint64 last) = vault.lastSettlement();
        if (block.timestamp < last + vault.PERIOD()) vm.warp(last + vault.PERIOD());
        _swapToTick(_currentTick()); // refresh the oracle at the current price
    }

    function _currentTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(id);
    }

    function _settledEvent()
        internal
        view
        returns (int256 vaultReturn, int256 benchReturn, int256 excess, uint256 fee, uint256 slashed)
    {
        bytes32 topic = keccak256("Settled(address,int256,int256,int256,uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == topic) {
                return abi.decode(logs[i].data, (int256, int256, int256, uint256, uint256));
            }
        }
        revert("no Settled event");
    }
}
