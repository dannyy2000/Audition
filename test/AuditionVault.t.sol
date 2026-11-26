// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AuditionVault} from "../src/AuditionVault.sol";
import {GhostMath} from "../src/libraries/GhostMath.sol";
import {AuditionSetup} from "./utils/AuditionSetup.sol";

/// @notice AuditionVault: in-kind pro-rata deposits and withdrawals, fees kept for depositors, swapless
/// rebalancing inside guardrails, and the migration guard.
contract AuditionVaultTest is AuditionSetup {
    using StateLibrary for *;

    address alice = makeAddr("alice");
    address mgr = makeAddr("manager");
    address attacker = makeAddr("attacker");

    function setUp() public {
        _deployAudition(600, 3600, 100e18, 100e18);
        hook.increaseObservationCardinalityNext(500);
        vault.setManager(mgr);
        _fund(alice, 1000e18);
    }

    // ---------------------------------------------------------------
    // Deposits and withdrawals
    // ---------------------------------------------------------------

    function test_firstDepositLocksDeadShares() public view {
        assertEq(vault.balanceOf(0x000000000000000000000000000000000000dEaD), vault.DEAD_SHARES());
        assertEq(vault.totalSupply(), vault.baseLiquidity());
    }

    function test_depositThenWithdrawReturnsPrincipal() public {
        _rebalanceTo(-1200, 1200); // with a managed range and idle tokens too
        uint256 b0 = currency0.balanceOf(alice);
        uint256 b1 = currency1.balanceOf(alice);
        vm.startPrank(alice);
        uint256 shares = vault.deposit(10e18, 10e18, 0);
        vault.withdraw(shares, 0, 0);
        vm.stopPrank();
        // Never more than paid; at most a few wei less (rounding favours the vault).
        assertLe(currency0.balanceOf(alice), b0);
        assertLe(currency1.balanceOf(alice), b1);
        assertApproxEqAbs(currency0.balanceOf(alice), b0, 10);
        assertApproxEqAbs(currency1.balanceOf(alice), b1, 10);
    }

    /// The amounts a depositor offers are a hard ceiling, whatever the price and whatever the vault holds.
    function testFuzz_depositNeverChargesMoreThanMax(int24 priceTick, uint256 max0, uint256 max1, bool managed)
        public
    {
        priceTick = int24(bound(priceTick, -3000, 3000));
        max0 = bound(max0, 1e9, 500e18);
        max1 = bound(max1, 1e9, 500e18);
        if (managed) _rebalanceTo(-1200, 1200);
        _swapToTick(priceTick);
        deal(Currency.unwrap(currency0), alice, max0); // exactly the maximum: any overcharge would revert
        deal(Currency.unwrap(currency1), alice, max1);
        vm.prank(alice);
        try vault.deposit(max0, max1, 0) returns (uint256 shares) {
            assertGt(shares, 0);
        } catch (bytes memory reason) {
            // Only acceptable failure: the offer is too small for even one share in the scarcer token.
            assertEq(bytes4(reason), AuditionVault.ZeroAmount.selector);
        }
    }

    /// Earned fees are collected before a deposit is priced, so a late depositor can't capture them.
    function test_lateDepositorDoesNotCaptureEarlierFees() public {
        for (uint256 i; i < 10; i++) {
            _swapToTick(900);
            _swapToTick(-900);
        }
        _swapToTick(0);
        uint160 p = _price();
        uint256 before = _valueOf(alice, p);
        vm.startPrank(alice);
        uint256 shares = vault.deposit(50e18, 50e18, 0);
        vault.withdraw(shares, 0, 0);
        vm.stopPrank();
        assertLe(_valueOf(alice, p), before, "no fee capture");
        assertGt(_balance0(address(vault)), 0, "fees collected into the vault");
    }

    /// Moving the price, depositing, moving it back and withdrawing does not pay.
    function test_depositSandwichIsUnprofitable() public {
        _rebalanceTo(-1200, 1200);
        _fund(attacker, 1e24);
        vm.startPrank(attacker);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        uint160 fair = _price();
        uint256 before = _valueOf(attacker, fair);
        _swapToTick(2000); // push the price
        uint256 shares = vault.deposit(100e18, 100e18, 0);
        _swapTo(key, fair); // restore it
        vault.withdraw(shares, 0, 0);
        vm.stopPrank();
        assertLt(_valueOf(attacker, fair), before, "sandwich loses money");
    }

    // ---------------------------------------------------------------
    // Rebalancing
    // ---------------------------------------------------------------

    /// No swap: the vault holds exactly the same tokens (at the same price) before and after a rebalance.
    function test_rebalanceIsSwapless() public {
        _rebalanceTo(-1200, 1200); // also collects all fees earned so far
        (uint256 a0, uint256 a1) = vault.totalAmounts();
        vm.prank(mgr);
        vault.rebalance(-600, 1800); // same block: no trades, no new fees in between
        (uint256 b0, uint256 b1) = vault.totalAmounts();
        assertApproxEqAbs(a0, b0, 5);
        assertApproxEqAbs(a1, b1, 5);
        assertGt(vault.managedLiquidity(), 0);
        assertEq(vault.managedLower(), -600);
        assertEq(vault.managedUpper(), 1800);
    }

    /// After a rebalance the full-range base layer holds about BASE_BPS of the vault's value.
    function test_rebalanceKeepsBaseLayerShare() public {
        _rebalanceTo(-1200, 1200);
        uint160 p = _price();
        uint256 baseValue = GhostMath.valueOf(
            vault.baseLiquidity(), p, TickMath.getSqrtPriceAtTick(-887220), TickMath.getSqrtPriceAtTick(887220)
        );
        uint256 nav = vault.navAt(0);
        assertApproxEqRel(baseValue, nav * vault.BASE_BPS() / 10_000, 0.001e18);
    }

    function test_onlyManagerCanRebalance() public {
        vm.expectRevert(AuditionVault.NotManager.selector);
        vault.rebalance(-1200, 1200);
    }

    function test_guardrails() public {
        _warpAndTrade(0);
        int24 twap = hook.twapTick(vault.TWAP_WINDOW());
        vm.startPrank(mgr);
        vm.expectRevert(AuditionVault.RangeTooNarrow.selector);
        vault.rebalance(-240, 240);
        vm.expectRevert(AuditionVault.RangeOffSpacing.selector);
        vault.rebalance(-1210, 1200);
        vm.expectRevert(abi.encodeWithSelector(AuditionVault.RangeExcludesTwap.selector, twap));
        vault.rebalance(600, 1800);
        vm.stopPrank();
    }

    /// Migration guard: a price pushed inside one block is far from the TWAP, so no move executes.
    function test_migrationGuardBlocksPushedPrice() public {
        _warpAndTrade(0);
        _swapToTick(1500); // same block: the TWAP barely moves
        int24 twap = hook.twapTick(vault.TWAP_WINDOW());
        assertLt(twap, 100);
        vm.prank(mgr);
        vm.expectRevert(abi.encodeWithSelector(AuditionVault.PriceAwayFromTwap.selector, int24(1500), twap));
        vault.rebalance(-1200, 1800);
    }

    function test_maxRebalancesPerDay() public {
        _warpAndTrade(0);
        vm.startPrank(mgr);
        for (uint256 i; i < vault.MAX_REBALANCES_PER_DAY(); i++) {
            vault.rebalance(-1200, 1200);
        }
        vm.expectRevert(AuditionVault.TooManyRebalances.selector);
        vault.rebalance(-1200, 1200);
        vm.stopPrank();
    }

    /// A withdrawal with a managed range takes the same fraction of every holding.
    function test_withdrawIsProRata() public {
        _rebalanceTo(-1200, 1200);
        vm.prank(alice);
        uint256 shares = vault.deposit(100e18, 100e18, 0);
        uint256 supply = vault.totalSupply();
        uint128 base = vault.baseLiquidity();
        uint128 managedBefore = vault.managedLiquidity();
        vm.prank(alice);
        vault.withdraw(shares, 0, 0);
        assertApproxEqAbs(vault.baseLiquidity(), base - uint256(base) * shares / supply, 2);
        assertApproxEqAbs(vault.managedLiquidity(), managedBefore - uint256(managedBefore) * shares / supply, 2);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// Give the oracle history around `tick` so the TWAP is meaningful, then rebalance.
    function _rebalanceTo(int24 lower, int24 upper) internal {
        _warpAndTrade(0);
        vm.prank(mgr);
        vault.rebalance(lower, upper);
    }

    function _warpAndTrade(int24 tick) internal {
        vm.warp(block.timestamp + 1800);
        _swapToTick(tick + 60);
        vm.warp(block.timestamp + 1800);
        _swapToTick(tick);
        vm.warp(block.timestamp + 1);
    }

    function _valueOf(address who, uint160 sqrtPrice) internal view returns (uint256) {
        return GhostMath.valueOfAmounts(currency0.balanceOf(who), currency1.balanceOf(who), sqrtPrice);
    }

    function _balance0(address who) internal view returns (uint256) {
        return currency0.balanceOf(who);
    }
}
