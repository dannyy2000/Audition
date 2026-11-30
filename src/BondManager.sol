// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ContestRegistry} from "./ContestRegistry.sol";
import {AuditionHook} from "./AuditionHook.sol";
import {AuditionVault} from "./AuditionVault.sol";
import {Settlement} from "./libraries/Settlement.sol";

/// @title BondManager
/// @notice Turns a promotion into a manager seat, and holds the manager's bond.
///
/// The challenger the registry promoted calls `postBond()`. The bond is sized from its own audition record:
/// sigma is the standard deviation of its daily paired scores, scaled to the settlement period, and
/// Bond = AUM x max(b_min, (z - k) x sigma). Posting it makes the challenger the vault's manager. At settlement
/// the vault calls `slash` for a shortfall; anything beyond the tolerance band k x sigma x AUM moves from the bond
/// into the vault. When a new manager takes over, the outgoing manager's remaining bond is released after a delay.
contract BondManager {
    using SafeERC20 for IERC20;

    error NotPromoted();
    error AlreadyManager();
    error NotVault();
    error NotDeployer();
    error VaultAlreadySet();
    error NothingToRelease();
    error ReleaseTooEarly();
    error SeasonNotOver();
    error WrongHook();
    error BondNotExhausted();

    ContestRegistry public registry; // the current season; replaced by the next season once it has finished
    AuditionHook public immutable hook;
    IERC20 public immutable quote; // bonds and slashes are in the pool's token1
    address private immutable deployer;
    uint256 public immutable DAYS_PER_PERIOD;
    uint256 public immutable RELEASE_DELAY;

    Settlement.Params public params;
    AuditionVault public vault;

    address public manager;
    uint256 public bond;
    uint256 public sigmaWad; // the manager's per-period audition volatility

    mapping(address => uint256) public releasable;
    mapping(address => uint256) public releaseAt;

    event BondPosted(address indexed manager, uint256 amount, uint256 sigmaWad, uint256 aum);
    event Slashed(address indexed manager, uint256 shortfall, uint256 paid);
    event BondReleased(address indexed manager, uint256 amount);
    event SeasonStarted(address indexed registry);
    event ManagerRemoved(address indexed manager);

    constructor(
        ContestRegistry _registry,
        IERC20 _quote,
        Settlement.Params memory _params,
        uint256 daysPerPeriod,
        uint256 releaseDelay
    ) {
        registry = _registry;
        hook = _registry.hook();
        quote = _quote;
        params = _params;
        DAYS_PER_PERIOD = daysPerPeriod;
        RELEASE_DELAY = releaseDelay;
        deployer = msg.sender;
    }

    /// @notice Link the vault once (the vault is deployed with this contract as its governor).
    function setVault(AuditionVault _vault) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(vault) != address(0)) revert VaultAlreadySet();
        vault = _vault;
    }

    /// @notice Connect the next season once the current one has finished. Auditions never stop: the next season's
    /// winner posts its bond and replaces the manager (after the outgoing manager's final settlement).
    function startSeason(ContestRegistry next) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (next.hook() != hook) revert WrongHook();
        if (registry.daysClosed() < registry.SEASON_DAYS()) revert SeasonNotOver();
        registry = next;
        emit SeasonStarted(address(next));
    }

    /// @notice The vault size (token1 value) the current bond covers: Bond / max(b_min, (z - k) x sigma).
    /// Unlimited while there is no manager. Shrinks when the bond is slashed.
    function capacity() external view returns (uint256) {
        if (manager == address(0)) return type(uint256).max;
        return Math.mulDiv(bond, 1e18, Settlement.bondFractionWad(params, sigmaWad));
    }

    function feeWad() external view returns (uint256) {
        return params.feeWad;
    }

    /// @notice The bond the promoted challenger must post right now, and the per-period sigma it is based on.
    function requiredBond() public view returns (uint256 amount, uint256 sigma, uint256 aum) {
        (uint256 n, int256 sum, uint256 sumSq) = registry.stats(registry.promoted());
        sigma = Settlement.periodSigmaWad(n, sum, sumSq, DAYS_PER_PERIOD);
        aum = vault.navAt(hook.twapTick(vault.TWAP_WINDOW()));
        amount = Settlement.bondSize(params, aum, sigma);
    }

    /// @notice The promoted challenger posts its bond and takes over the vault.
    function postBond() external returns (uint256 amount) {
        address promoted = registry.promoted();
        if (msg.sender != promoted) revert NotPromoted();
        if (manager == promoted) revert AlreadyManager();
        uint256 sigma;
        uint256 aum;
        (amount, sigma, aum) = requiredBond();
        quote.safeTransferFrom(msg.sender, address(this), amount);

        // The vault settles the outgoing manager first; any slash comes out of its bond, still recorded here.
        address outgoing = manager;
        vault.setManager(promoted);
        if (outgoing != address(0)) {
            releasable[outgoing] += bond;
            releaseAt[outgoing] = block.timestamp + RELEASE_DELAY;
        }
        (manager, bond, sigmaWad) = (promoted, amount, sigma);
        emit BondPosted(promoted, amount, sigma, aum);
    }

    /// @notice Called by the vault at settlement with the period's shortfall against the benchmark.
    function slash(uint256 shortfall, uint256 aum) external returns (uint256 paid) {
        if (msg.sender != address(vault)) revert NotVault();
        paid = Settlement.slashAmount(params, bond, shortfall, sigmaWad, aum);
        if (paid > 0) {
            bond -= paid;
            quote.safeTransfer(address(vault), paid);
        }
        emit Slashed(manager, shortfall, paid);
    }

    /// @notice A manager whose bond has been slashed to zero has nothing left at stake and depositors are no longer
    /// insured, so anyone can remove it: the vault is final-settled and goes back to passive until a newly promoted
    /// challenger posts a bond.
    function removeExhausted() external {
        if (manager == address(0) || bond > 0) revert BondNotExhausted();
        address gone = manager;
        vault.setManager(address(0));
        (manager, sigmaWad) = (address(0), 0);
        emit ManagerRemoved(gone);
    }

    /// @notice An outgoing manager collects what is left of its bond after the release delay.
    function releaseBond() external {
        uint256 amount = releasable[msg.sender];
        if (amount == 0) revert NothingToRelease();
        if (block.timestamp < releaseAt[msg.sender]) revert ReleaseTooEarly();
        releasable[msg.sender] = 0;
        quote.safeTransfer(msg.sender, amount);
        emit BondReleased(msg.sender, amount);
    }
}
