// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AuditionHook} from "./AuditionHook.sol";
import {GhostMath} from "./libraries/GhostMath.sol";

/// @title ContestRegistry
/// @notice Runs an audition season: contestants (human or AI) commit ghost ranges hour by hour, every range is
/// scored against the incumbent on the same price path, and a contestant is promoted only when its paired
/// t-statistic clears a multiple-testing-corrected bar at a fixed checkpoint.
///
/// Flow for epoch e:
/// - during e - 1: `commit(e, hash(contestant, e, range, salt, reason))`. Nobody can copy a range in time or react
///   to a trade already in the mempool, and an AI's stated reason is locked in before the result is known.
/// - during e + 1: `reveal(e, range, salt, reason)` scores the epoch immediately.
/// - after each day: `closeDay()` turns epoch scores into the day's paired score d = sum(ghost - incumbent),
///   and on checkpoint days runs the promotion test.
///
/// A missed reveal scores -100% (the whole epoch's capital). No range can lose more than that, so withholding a
/// bad result never scores better than revealing it: there is no free option in commit-reveal.
///
/// Scoring: every ghost starts each epoch with the same `CAPITAL` (in token1) at the boundary TWAP price, buys
/// as much liquidity in its range as that capital allows (capped, see below), and is valued at the next
/// boundary's TWAP price plus the exact fees that liquidity would have earned. Uninvested capital is held in
/// token1. The incumbent is the passive full-range position, scored the same way.
///
/// R1 defence: ghost liquidity is capped at `LIQUIDITY_CAP_WAD` (rho) times the lowest active pool liquidity at any
/// moment of the epoch. Wash trading pays fees on the vault's liquidity at the time, which is never below that
/// minimum, so inflating a ghost's fees costs at least 1/rho times the gain, paid to the vault. Using the epoch
/// minimum means a deposit just before a reveal, or a withdrawal just before wash trading, can't loosen the bound.
/// Limit: an attacker who is also a vault depositor gets back their share of those fees, which weakens the bound
/// by that share.
contract ContestRegistry {
    error RegistrationClosed();
    error SeasonFull();
    error WrongStake();
    error AlreadyRegistered();
    error NotContestant();
    error WrongEpoch();
    error NoCommitment();
    error AlreadyRevealed();
    error BadReveal();
    error RangeTooNarrow();
    error DayNotOver();
    error SeasonOver();
    error InvalidConfig();
    error SeasonNotOver();
    error NothingToWithdraw();

    uint256 internal constant WAD = 1e18;

    /// @notice What a missed reveal scores: losing the whole epoch's capital, the worst any range can do.
    int256 public constant MISSED_REVEAL_RETURN_WAD = -1e18;

    struct Config {
        uint256 slots; // S: the bar is corrected for this many contestants, not for registrations
        uint256 startEpoch; // first scored epoch
        uint256 epochsPerDay;
        uint256 capital; // token1 value each ghost starts every epoch with
        uint256 entryStake; // native currency, refunded after the season
        int24 minWidth; // guardrail: minimum range width in ticks
        uint256 liquidityCapWad; // rho
        uint256 minDailySdWad; // risk floor: the t-statistic never assumes a daily sd below this (0 = off)
        uint256[] checkpointDays; // e.g. 21, 28, 35, 42 (strictly increasing, last = season length)
        uint256[] barsWad; // one-sided Student-t critical values at alpha / (slots * checkpoints)
    }

    struct EpochScore {
        int256 incumbentReturnWad;
        bool scored;
    }

    struct Stats {
        uint256 count; // days scored
        int256 sumWad; // sum of daily paired scores d
        uint256 sumSqWad2; // sum of d^2 (WAD^2 scale)
    }

    AuditionHook public immutable hook;
    uint256 public immutable SLOTS;
    uint256 public immutable START_EPOCH;
    uint256 public immutable EPOCHS_PER_DAY;
    uint256 public immutable SEASON_DAYS;
    uint256 public immutable CAPITAL;
    uint256 public immutable ENTRY_STAKE;
    int24 public immutable MIN_WIDTH;
    uint256 public immutable LIQUIDITY_CAP_WAD;
    uint256 public immutable MIN_DAILY_SD_WAD;
    int24 public immutable INCUMBENT_LOWER;
    int24 public immutable INCUMBENT_UPPER;

    uint256[] public checkpointDays;
    uint256[] public barsWad;

    address[] public contestants;
    mapping(address => bool) public isContestant;
    mapping(address => uint256) public stakeOf;

    mapping(address => mapping(uint256 epoch => bytes32)) public commitments;
    mapping(address => mapping(uint256 epoch => bool)) public revealed;
    mapping(address => mapping(uint256 epoch => int256)) public ghostReturnWad;
    mapping(uint256 epoch => EpochScore) public epochScores;

    mapping(address => Stats) public stats;
    mapping(address => mapping(uint256 day => int256)) public dailyScoreWad;
    uint256 public daysClosed;

    address public promoted;
    uint256 public promotedOnDay;

    event Registered(address indexed contestant);
    event Committed(address indexed contestant, uint256 indexed epoch, bytes32 commitment);
    event Revealed(
        address indexed contestant,
        uint256 indexed epoch,
        int24 tickLower,
        int24 tickUpper,
        int256 returnWad,
        string reason
    );
    event EpochScored(uint256 indexed epoch, int256 incumbentReturnWad);
    event DayClosed(uint256 indexed day);
    event CheckpointTested(uint256 indexed day, uint256 barWad);
    event Promoted(address indexed contestant, uint256 indexed day, int256 tStatWad);

    constructor(AuditionHook _hook, Config memory c) {
        uint256 n = c.checkpointDays.length;
        if (c.slots == 0 || c.epochsPerDay == 0 || c.capital == 0 || n == 0 || n != c.barsWad.length) {
            revert InvalidConfig();
        }
        for (uint256 i = 1; i < n; i++) {
            if (c.checkpointDays[i] <= c.checkpointDays[i - 1]) revert InvalidConfig();
        }
        if (c.checkpointDays[0] < 2 || c.startEpoch == 0) revert InvalidConfig(); // t needs >= 2 days

        hook = _hook;
        SLOTS = c.slots;
        START_EPOCH = c.startEpoch;
        EPOCHS_PER_DAY = c.epochsPerDay;
        SEASON_DAYS = c.checkpointDays[n - 1];
        CAPITAL = c.capital;
        ENTRY_STAKE = c.entryStake;
        MIN_WIDTH = c.minWidth;
        LIQUIDITY_CAP_WAD = c.liquidityCapWad;
        MIN_DAILY_SD_WAD = c.minDailySdWad;
        checkpointDays = c.checkpointDays;
        barsWad = c.barsWad;

        // Incumbent and benchmark: the widest grid-aligned range inside the pool's usable ticks.
        int24 grid = _hook.GRID_SPACING();
        INCUMBENT_LOWER = -(TickMath.MAX_TICK / grid) * grid;
        INCUMBENT_UPPER = (TickMath.MAX_TICK / grid) * grid;
    }

    // ---------------------------------------------------------------
    // Contestants
    // ---------------------------------------------------------------

    function register() external payable {
        if (hook.currentEpoch() >= START_EPOCH) revert RegistrationClosed();
        if (contestants.length >= SLOTS) revert SeasonFull();
        if (msg.value != ENTRY_STAKE) revert WrongStake();
        if (isContestant[msg.sender]) revert AlreadyRegistered();
        isContestant[msg.sender] = true;
        stakeOf[msg.sender] = msg.value;
        contestants.push(msg.sender);
        emit Registered(msg.sender);
    }

    /// @notice The commitment a contestant must submit for `epoch`.
    function commitmentFor(
        address contestant,
        uint256 epoch,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt,
        string calldata reason
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(contestant, epoch, tickLower, tickUpper, salt, keccak256(bytes(reason))));
    }

    /// @notice Commit to a range for the next epoch.
    function commit(uint256 epoch, bytes32 commitment) external {
        if (!isContestant[msg.sender]) revert NotContestant();
        hook.checkpoint();
        if (epoch != hook.currentEpoch() + 1) revert WrongEpoch();
        if (epoch < START_EPOCH || epoch >= _seasonEndEpoch()) revert WrongEpoch();
        _scorePrevious();
        commitments[msg.sender][epoch] = commitment;
        emit Committed(msg.sender, epoch, commitment);
    }

    /// @notice Reveal last epoch's range; it is scored on the spot.
    function reveal(uint256 epoch, int24 tickLower, int24 tickUpper, bytes32 salt, string calldata reason)
        external
        returns (int256 returnWad)
    {
        hook.checkpoint();
        if (hook.currentEpoch() != epoch + 1) revert WrongEpoch();
        bytes32 c = commitments[msg.sender][epoch];
        if (c == bytes32(0)) revert NoCommitment();
        if (revealed[msg.sender][epoch]) revert AlreadyRevealed();
        if (c != commitmentFor(msg.sender, epoch, tickLower, tickUpper, salt, reason)) revert BadReveal();
        if (tickUpper - tickLower < MIN_WIDTH) revert RangeTooNarrow();

        _scoreIncumbent(epoch);
        returnWad = epochReturnWad(epoch, tickLower, tickUpper);
        revealed[msg.sender][epoch] = true;
        ghostReturnWad[msg.sender][epoch] = returnWad;
        emit Revealed(msg.sender, epoch, tickLower, tickUpper, returnWad, reason);
    }

    /// @notice Score the incumbent for the epoch that just ended. Anyone can call; commit and reveal do it too.
    function scorePrevious() external {
        hook.checkpoint();
        _scorePrevious();
    }

    function withdrawStake() external {
        if (daysClosed < SEASON_DAYS) revert SeasonNotOver();
        uint256 stake = stakeOf[msg.sender];
        if (stake == 0) revert NothingToWithdraw();
        stakeOf[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: stake}("");
        require(ok);
    }

    // ---------------------------------------------------------------
    // Days and promotion
    // ---------------------------------------------------------------

    /// @notice Close the next day once every reveal window for it has passed.
    function closeDay() external {
        uint256 day = daysClosed;
        if (day >= SEASON_DAYS) revert SeasonOver();
        uint256 first = START_EPOCH + day * EPOCHS_PER_DAY;
        uint256 end = first + EPOCHS_PER_DAY;
        if (hook.currentEpoch() < end + 1) revert DayNotOver();

        for (uint256 i; i < contestants.length; i++) {
            address who = contestants[i];
            int256 d;
            for (uint256 e = first; e < end; e++) {
                EpochScore memory s = epochScores[e];
                if (!s.scored) continue; // no data for anyone: the epoch is void
                int256 r = revealed[who][e] ? ghostReturnWad[who][e] : MISSED_REVEAL_RETURN_WAD;
                d += r - s.incumbentReturnWad;
            }
            dailyScoreWad[who][day] = d;
            Stats storage st = stats[who];
            st.count += 1;
            st.sumWad += d;
            st.sumSqWad2 += uint256(d * d);
        }
        daysClosed = day + 1;
        emit DayClosed(day);
        _maybePromote(day + 1);
    }

    /// @notice Paired t-statistic of a contestant's daily scores, in WAD. Zero with fewer than 2 days.
    function tStatWad(address who) public view returns (int256) {
        Stats memory st = stats[who];
        return tStatOf(st.count, st.sumWad, st.sumSqWad2);
    }

    /// @notice t = mean / (sd / sqrt(n)) = S1 * sqrt(n - 1) / sqrt(n * S2 - S1^2), with sd floored at
    /// MIN_DAILY_SD_WAD. The floor stops a "tail seller" (small gains most days, a rare large loss not yet seen)
    /// from looking risk-free: its measured sd is tiny, so without a floor its t explodes (research/e7_betting.py).
    function tStatOf(uint256 n, int256 sumWad, uint256 sumSqWad2) public view returns (int256) {
        if (n < 2) return 0;
        uint256 s1Abs = uint256(sumWad >= 0 ? sumWad : -sumWad);
        uint256 s1Sq = s1Abs * s1Abs;
        uint256 nS2 = n * sumSqWad2;
        uint256 spread = nS2 > s1Sq ? nS2 - s1Sq : 0; // = n (n - 1) sd^2
        uint256 floorSpread = n * (n - 1) * MIN_DAILY_SD_WAD * MIN_DAILY_SD_WAD;
        if (spread < floorSpread) spread = floorSpread;
        if (spread == 0) return sumWad > 0 ? type(int256).max : (sumWad < 0 ? type(int256).min : int256(0));
        uint256 t = Math.mulDiv(s1Abs, Math.sqrt((n - 1) * WAD * WAD), Math.sqrt(spread));
        return sumWad >= 0 ? int256(t) : -int256(t);
    }

    function _maybePromote(uint256 dayNumber) internal {
        if (promoted != address(0)) return;
        for (uint256 k; k < checkpointDays.length; k++) {
            if (checkpointDays[k] != dayNumber) continue;
            uint256 bar = barsWad[k];
            emit CheckpointTested(dayNumber, bar);
            address best;
            int256 bestT;
            for (uint256 i; i < contestants.length; i++) {
                int256 t = tStatWad(contestants[i]);
                if (t >= int256(bar) && t > bestT) (best, bestT) = (contestants[i], t);
            }
            if (best != address(0)) {
                (promoted, promotedOnDay) = (best, dayNumber);
                emit Promoted(best, dayNumber, bestT);
            }
            return;
        }
    }

    // ---------------------------------------------------------------
    // Scoring
    // ---------------------------------------------------------------

    /// @notice Return of a ghost holding `CAPITAL` in [tickLower, tickUpper] over `epoch`, in WAD.
    /// Callable only during `epoch + 1` (the hook can rebuild fee growth for the current and previous epoch).
    function epochReturnWad(uint256 epoch, int24 tickLower, int24 tickUpper) public view returns (int256) {
        uint160 sqrtStart = TickMath.getSqrtPriceAtTick(hook.boundaryTick(epoch));
        uint160 sqrtEnd = TickMath.getSqrtPriceAtTick(hook.boundaryTick(epoch + 1));
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickUpper);

        uint128 liquidity = GhostMath.liquidityFor(CAPITAL, sqrtStart, sqrtA, sqrtB);
        uint256 cap = Math.mulDiv(hook.epochSnapshot(epoch).minActiveLiquidity, LIQUIDITY_CAP_WAD, WAD);
        if (liquidity > cap) liquidity = uint128(cap);
        uint256 idle = CAPITAL - GhostMath.valueOf(liquidity, sqrtStart, sqrtA, sqrtB);

        uint256 endValue = GhostMath.valueOf(liquidity, sqrtEnd, sqrtA, sqrtB) + idle
            + _feeValue(epoch, tickLower, tickUpper, liquidity, sqrtEnd);
        return (int256(endValue) - int256(CAPITAL)) * int256(WAD) / int256(CAPITAL);
    }

    function _feeValue(uint256 epoch, int24 tickLower, int24 tickUpper, uint128 liquidity, uint160 sqrtEnd)
        internal
        view
        returns (uint256)
    {
        (uint256 start0, uint256 start1) = hook.ghostFeeGrowthInsideAt(epoch, tickLower, tickUpper);
        (uint256 end0, uint256 end1) = hook.ghostFeeGrowthInsideAt(epoch + 1, tickLower, tickUpper);
        uint256 fee0;
        uint256 fee1;
        unchecked {
            (fee0, fee1) = GhostMath.feesOf(liquidity, end0 - start0, end1 - start1);
        }
        return GhostMath.valueOfAmounts(fee0, fee1, sqrtEnd);
    }

    function _scorePrevious() internal {
        uint256 current = hook.currentEpoch();
        if (current == 0) return;
        uint256 previous = current - 1;
        // Scoring an epoch needs snapshots at its start, end and the epoch before (for the TWAP). If the pool went
        // untouched for a whole epoch (a quiet hour, or a halted chain), that epoch is void: nobody is scored for it
        // (closeDay skips unscored epochs), and commits for later epochs still go through.
        if (previous < START_EPOCH || previous >= _seasonEndEpoch()) return;
        if (!hook.recorded(previous - 1) || !hook.recorded(previous) || !hook.recorded(current)) return;
        _scoreIncumbent(previous);
    }

    function _scoreIncumbent(uint256 epoch) internal {
        EpochScore storage s = epochScores[epoch];
        if (s.scored) return;
        int256 r = epochReturnWad(epoch, INCUMBENT_LOWER, INCUMBENT_UPPER);
        (s.incumbentReturnWad, s.scored) = (r, true);
        emit EpochScored(epoch, r);
    }

    function _seasonEndEpoch() internal view returns (uint256) {
        return START_EPOCH + SEASON_DAYS * EPOCHS_PER_DAY;
    }

    function contestantCount() external view returns (uint256) {
        return contestants.length;
    }
}
