// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BaseCustomAccounting} from "@openzeppelin/uniswap-hooks/base/BaseCustomAccounting.sol";
import {AuditionHook} from "../src/AuditionHook.sol";
import {ContestRegistry} from "../src/ContestRegistry.sol";

/// @notice A full audition season on-chain: hourly commit-reveal, scoring against the passive incumbent, daily
/// closes and checkpoint promotion.
contract ContestRegistryTest is Test, Deployers {
    using StateLibrary for *;

    uint32 constant EPOCH = 3600;
    int24 constant GRID = 600;
    uint256 constant EPOCHS_PER_DAY = 4;
    uint256 constant STAKE = 0.01 ether;

    AuditionHook hook;
    ContestRegistry registry;

    address skilled = makeAddr("skilled");
    address random1 = makeAddr("random1");
    address random2 = makeAddr("random2");
    address lazy = makeAddr("lazy");
    address[] players;

    struct Pick {
        int24 lower;
        int24 upper;
        bytes32 salt;
    }

    mapping(address => mapping(uint256 => Pick)) picks;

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

        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams(1000e18, 1000e18, 0, 0, type(uint256).max, 0, 0, bytes32(0))
        );

        registry = new ContestRegistry(hook, _config());
        players = [skilled, random1, random2, lazy];
        for (uint256 i; i < players.length; i++) {
            vm.deal(players[i], 1 ether);
            vm.prank(players[i]);
            registry.register{value: STAKE}();
        }
    }

    function _config() internal view returns (ContestRegistry.Config memory c) {
        uint256[] memory checkpoints = new uint256[](4);
        uint256[] memory bars = new uint256[](4);
        // Student-t, one-sided, alpha = 5% / (4 slots * 4 checkpoints), df = day - 1 (research/e1_luck.py method).
        (checkpoints[0], bars[0]) = (3, 12589740561189271552);
        (checkpoints[1], bars[1]) = (4, 6895230518289723392);
        (checkpoints[2], bars[2]) = (5, 5261057575065802752);
        (checkpoints[3], bars[3]) = (6, 4525716258673637376);
        c = ContestRegistry.Config({
            slots: 4,
            startEpoch: hook.currentEpoch() + 2,
            epochsPerDay: EPOCHS_PER_DAY,
            capital: 1e18,
            entryStake: STAKE,
            minWidth: 1200,
            liquidityCapWad: 0.5e18, // rho: see test/R1WashTrade.t.sol
            checkpointDays: checkpoints,
            barsWad: bars
        });
    }

    // ---------------------------------------------------------------
    // Full season
    // ---------------------------------------------------------------

    /// Range-bound market around tick 0. The skilled contestant knows the regime and sits in a narrow range around
    /// it; the random contestants pick random ranges; the lazy one commits but never reveals.
    function test_fullSeason_skilledPromoted_othersNot() public {
        _runSeason();

        assertEq(registry.daysClosed(), registry.SEASON_DAYS());
        assertEq(registry.promoted(), skilled, "skilled contestant promoted");
        assertGe(registry.tStatWad(skilled), int256(registry.barsWad(0)) / 2);
        for (uint256 i = 1; i < players.length; i++) {
            assertLt(registry.tStatWad(players[i]), int256(registry.barsWad(3)), "no-skill contestant below bar");
        }

        // A missed reveal scores -100%, so lazy never beats anyone that revealed.
        for (uint256 day; day < registry.SEASON_DAYS(); day++) {
            assertLe(registry.dailyScoreWad(lazy, day), registry.dailyScoreWad(random1, day));
            assertLe(registry.dailyScoreWad(lazy, day), registry.dailyScoreWad(skilled, day));
        }

        console2.log("promoted on day", registry.promotedOnDay());
        for (uint256 i; i < players.length; i++) {
            console2.log(vm.getLabel(players[i]));
            console2.log("  t-stat x1e4:", registry.tStatWad(players[i]) / 1e14);
        }

        // Stakes come back after the season.
        uint256 before = skilled.balance;
        vm.prank(skilled);
        registry.withdrawStake();
        assertEq(skilled.balance, before + STAKE);
    }

    // ---------------------------------------------------------------
    // Scoring sanity
    // ---------------------------------------------------------------

    /// A ghost in the incumbent's own range scores exactly the incumbent's return.
    function test_incumbentRangeScoresIncumbentReturn() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start - 1);
        _commit(skilled, start, registry.INCUMBENT_LOWER(), registry.INCUMBENT_UPPER(), "copy the benchmark");
        _toEpoch(start);
        _market(start);
        _toEpoch(start + 1);
        int256 r = _reveal(skilled, start, "copy the benchmark");
        (int256 incumbent,) = registry.epochScores(start);
        assertEq(r, incumbent);
    }

    /// Withholding a bad result never beats revealing it: a missed reveal scores -100%, the worst any range can do.
    /// The same day is played twice; random1 holds a range that loses to the incumbent in this market.
    function test_withholdingABadRevealNeverHelps() public {
        uint256 start = registry.START_EPOCH();
        uint256 snapshot = vm.snapshotState();
        int256 revealedScore = _playDayWithBadRange(start, true);
        vm.revertToState(snapshot);
        int256 withheldScore = _playDayWithBadRange(start, false);

        assertLt(revealedScore, 0, "the range really is bad");
        assertGt(revealedScore, withheldScore, "revealing beats withholding");
        assertEq(registry.MISSED_REVEAL_RETURN_WAD(), -1e18);
    }

    function _playDayWithBadRange(uint256 start, bool reveal) internal returns (int256) {
        for (uint256 e = start - 1; e <= start + EPOCHS_PER_DAY + 1; e++) {
            _toEpoch(e);
            if (reveal && e > start && e <= start + EPOCHS_PER_DAY) _reveal(random1, e - 1, "bad");
            registry.scorePrevious();
            if (e + 1 >= start && e + 1 < start + EPOCHS_PER_DAY) _commit(random1, e + 1, 4800, 6000, "bad");
            if (e < start + EPOCHS_PER_DAY) _market(e);
        }
        registry.closeDay();
        return registry.dailyScoreWad(random1, 0);
    }

    // ---------------------------------------------------------------
    // Commit-reveal integrity
    // ---------------------------------------------------------------

    function test_revealWithChangedReasonReverts() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start - 1);
        _commit(skilled, start, -600, 600, "range-bound around 0");
        _toEpoch(start + 1);
        Pick memory p = picks[skilled][start];
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.BadReveal.selector);
        registry.reveal(start, p.lower, p.upper, p.salt, "I always knew it would trend"); // reason rewritten
    }

    function test_revealWithDifferentRangeReverts() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start - 1);
        _commit(skilled, start, -600, 600, "r");
        _toEpoch(start + 1);
        Pick memory p = picks[skilled][start];
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.BadReveal.selector);
        registry.reveal(start, p.lower, p.upper + GRID, p.salt, "r");
    }

    function test_commitOnlyForNextEpoch() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start);
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.WrongEpoch.selector);
        registry.commit(start, keccak256("already running")); // the epoch has started: too late

        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.WrongEpoch.selector);
        registry.commit(start + 2, keccak256("too early"));
    }

    function test_revealOnlyInFollowingEpoch() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start - 1);
        _commit(skilled, start, -600, 600, "r");
        Pick memory p = picks[skilled][start];

        _toEpoch(start); // epoch still running: revealing now would leak the range
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.WrongEpoch.selector);
        registry.reveal(start, p.lower, p.upper, p.salt, "r");

        _toEpoch(start + 2); // window closed
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.WrongEpoch.selector);
        registry.reveal(start, p.lower, p.upper, p.salt, "r");
    }

    function test_rangeNarrowerThanGuardrailReverts() public {
        uint256 start = registry.START_EPOCH();
        _toEpoch(start - 1);
        _commit(skilled, start, 0, 600, "r");
        _toEpoch(start + 1);
        Pick memory p = picks[skilled][start];
        vm.prank(skilled);
        vm.expectRevert(ContestRegistry.RangeTooNarrow.selector);
        registry.reveal(start, p.lower, p.upper, p.salt, "r");
    }

    function test_registrationClosesAtSeasonStart() public {
        _toEpoch(registry.START_EPOCH());
        address late = makeAddr("late");
        vm.deal(late, 1 ether);
        vm.prank(late);
        vm.expectRevert(ContestRegistry.RegistrationClosed.selector);
        registry.register{value: STAKE}();
    }

    // ---------------------------------------------------------------
    // Season driver
    // ---------------------------------------------------------------

    function _runSeason() internal {
        uint256 start = registry.START_EPOCH();
        uint256 end = start + registry.SEASON_DAYS() * EPOCHS_PER_DAY;

        for (uint256 e = start - 1; e <= end + 1; e++) {
            _toEpoch(e);
            // 1. reveal last epoch (lazy never does)
            if (e > start && e <= end) {
                _reveal(skilled, e - 1, "range-bound: tight range around 0");
                _reveal(random1, e - 1, "random");
                _reveal(random2, e - 1, "random");
            }
            registry.scorePrevious();
            // 2. close any finished day
            while (
                registry.daysClosed() < registry.SEASON_DAYS()
                    && e >= start + (registry.daysClosed() + 1) * EPOCHS_PER_DAY + 1
            ) {
                registry.closeDay();
            }
            // 3. commit for the next epoch
            if (e + 1 >= start && e + 1 < end) {
                _commit(skilled, e + 1, -600, 600, "range-bound: tight range around 0");
                (int24 l1, int24 u1) = _randomRange(e + 1, 1);
                (int24 l2, int24 u2) = _randomRange(e + 1, 2);
                _commit(random1, e + 1, l1, u1, "random");
                _commit(random2, e + 1, l2, u2, "random");
                _commit(lazy, e + 1, -600, 600, "will not reveal");
            }
            // 4. the market trades during the epoch
            if (e <= end) _market(e);
        }
    }

    /// Range-bound flow: the price swings around tick 0 with random amplitude and ends near 0.
    function _market(uint256 e) internal {
        uint256 t0 = hook.epochStart(e);
        for (uint256 k; k < 6; k++) {
            vm.warp(t0 + 300 + k * 500);
            int24 amplitude = int24(int256(120 + uint256(keccak256(abi.encode("amp", e, k))) % 360));
            _swapTo(k % 2 == 0 ? amplitude : -amplitude);
        }
        vm.warp(t0 + 3400);
        _swapTo(int24(int256(uint256(keccak256(abi.encode("end", e))) % 240)) - 120);
    }

    function _randomRange(uint256 e, uint256 who) internal pure returns (int24 lower, int24 upper) {
        uint256 h = uint256(keccak256(abi.encode("range", e, who)));
        lower = (int24(int256(h % 31)) - 15) * GRID; // -9000 .. 9000
        upper = lower + int24(int256(2 + (h >> 8) % 7)) * GRID; // width 1200 .. 4800
    }

    function _commit(address who, uint256 epoch, int24 lower, int24 upper, string memory reason) internal {
        bytes32 salt = keccak256(abi.encode(who, epoch, "salt"));
        picks[who][epoch] = Pick(lower, upper, salt);
        bytes32 c = registry.commitmentFor(who, epoch, lower, upper, salt, reason);
        vm.prank(who);
        registry.commit(epoch, c);
    }

    function _reveal(address who, uint256 epoch, string memory reason) internal returns (int256) {
        Pick memory p = picks[who][epoch];
        vm.prank(who);
        return registry.reveal(epoch, p.lower, p.upper, p.salt, reason);
    }

    function _toEpoch(uint256 e) internal {
        uint256 t = hook.epochStart(e) + 10;
        if (block.timestamp < t) vm.warp(t);
        hook.checkpoint();
    }

    function _swapTo(int24 tick) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        (uint160 p,,,) = manager.getSlot0(key.toId());
        if (p == target) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: target < p, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }
}
