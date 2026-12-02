// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AuditionHook} from "../src/AuditionHook.sol";
import {AuditionVault} from "../src/AuditionVault.sol";
import {ContestRegistry} from "../src/ContestRegistry.sol";
import {BondManager} from "../src/BondManager.sol";
import {Settlement} from "../src/libraries/Settlement.sol";

/// @notice Deploys the full Audition stack and writes the addresses to deployments/<chainid>.json.
///
/// Local (anvil): also deploys a PoolManager, two test tokens and a swap router, and funds the deployer.
///   anvil
///   forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
///     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
///
/// Testnet: set POOL_MANAGER, TOKEN0 and TOKEN1 (TOKEN0 < TOKEN1, deployer must hold both).
///
/// Season settings (env, with defaults): EPOCH_LENGTH (3600 s), SLOTS (4), GRID (600 ticks; 60 lets contestants
/// express ~0.6% steps; minimum range width is 2 x GRID), MIN_DAILY_SD_WAD (0.5%/day risk floor),
/// VAULT_PERIOD_DAYS (7), VAULT_MIN_WIDTH (600 ticks).
/// DEMO=1: a short season with checkpoints on days 3-6 and daily settlement, to show the whole lifecycle in minutes:
///   DEMO=1 GRID=60 VAULT_MIN_WIDTH=240 forge script script/Deploy.s.sol ...
/// Promotion bars are one-sided Student-t critical values at 5% / (SLOTS x 4 checkpoints), computed off-chain:
///   python3 -c "from scipy.stats import t; S=4; [print(int(round(t.ppf(1-0.05/(S*4), d-1)*1e18))) for d in (21,28,35,42)]"
contract Deploy is Script {
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG
    );

    uint24 constant FEE = 3000;
    int24 constant TICK_SPACING = 60;
    int24 constant MAX_ABS_TICK_DELTA = 9116; // oracle: largest tick move recorded per block
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    struct Deployed {
        address poolManager;
        address token0;
        address token1;
        address swapRouter;
        AuditionHook hook;
        AuditionVault vault;
        ContestRegistry registry;
        BondManager bonds;
    }

    function run() external returns (Deployed memory d) {
        uint32 epochLength = uint32(vm.envOr("EPOCH_LENGTH", uint256(3600)));
        // The demo season has 6 slots (2 AIs, 2 bots, 2 open for anyone to register); the default season has 4.
        uint256 slots = vm.envOr("DEMO", false) ? 6 : vm.envOr("SLOTS", uint256(4));
        require(slots == (vm.envOr("DEMO", false) ? 6 : 4), "bars below are for 4 slots (6 in the demo)");
        address deployer = msg.sender;

        vm.startBroadcast();
        _base(d, deployer);
        _audition(d, deployer, epochLength, slots);
        _pool(d, deployer);
        vm.stopBroadcast();

        _write(d, epochLength);
    }

    /// PoolManager: deployed fresh on a local chain, or the chain's real v4 PoolManager (POOL_MANAGER). Tokens: test
    /// tokens (freely mintable) and a swap router are deployed unless TOKEN0 and TOKEN1 are given.
    function _base(Deployed memory d, address deployer) internal {
        d.poolManager = vm.envOr("POOL_MANAGER", address(0));
        if (d.poolManager == address(0)) d.poolManager = address(new PoolManager(deployer));
        if (vm.envOr("TOKEN0", address(0)) == address(0)) {
            MockERC20 a = new MockERC20("Test Token A", "TKA", 18);
            MockERC20 b = new MockERC20("Test Token B", "TKB", 18);
            (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
            t0.mint(deployer, 1_000_000e18);
            t1.mint(deployer, 1_000_000e18);
            (d.token0, d.token1) = (address(t0), address(t1));
            d.swapRouter = address(new PoolSwapTest(IPoolManager(d.poolManager)));
        } else {
            d.token0 = vm.envAddress("TOKEN0");
            d.token1 = vm.envAddress("TOKEN1");
            require(d.token0 < d.token1, "TOKEN0 must sort below TOKEN1");
            d.swapRouter = vm.envOr("SWAP_ROUTER", address(0));
        }
    }

    function _audition(Deployed memory d, address deployer, uint32 epochLength, uint256 slots) internal {
        // Ghost ranges sit on a grid (a multiple of the tick spacing, 60). Finer grids let contestants express finer
        // ranges at a little more gas per swap (the hook updates every grid tick a swap crosses).
        int24 grid = int24(int256(vm.envOr("GRID", uint256(600))));
        int24 minWidth = 2 * grid;
        // The hook's address encodes its permissions: mine a CREATE2 salt that gives the right flag bits.
        bytes memory args = abi.encode(IPoolManager(d.poolManager), grid, MAX_ABS_TICK_DELTA, epochLength, deployer);
        (address predicted, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, FLAGS, type(AuditionHook).creationCode, args);
        d.hook =
            new AuditionHook{salt: salt}(IPoolManager(d.poolManager), grid, MAX_ABS_TICK_DELTA, epochLength, deployer);
        require(address(d.hook) == predicted, "hook address mismatch");

        uint256[] memory checkpoints = new uint256[](4);
        uint256[] memory bars = new uint256[](4);
        if (vm.envOr("DEMO", false)) {
            // Demo season: checkpoints on days 3-6, 6 slots. Same method (5% / (6 slots x 4 checkpoints)); fewer
            // days, so much higher bars.
            (checkpoints[0], bars[0]) = (3, 15_443_479_007_040_620_544);
            (checkpoints[1], bars[1]) = (4, 7_939_750_734_466_191_360);
            (checkpoints[2], bars[2]) = (5, 5_885_305_081_781_699_584);
            (checkpoints[3], bars[3]) = (6, 4_982_528_362_247_961_600);
        } else {
            (checkpoints[0], bars[0]) = (21, 3_055_021_420_736_675_328);
            (checkpoints[1], bars[1]) = (28, 2_965_612_929_245_558_272);
            (checkpoints[2], bars[2]) = (35, 2_915_162_675_864_831_488);
            (checkpoints[3], bars[3]) = (42, 2_882_773_436_124_692_480);
        }
        d.registry = new ContestRegistry(
            d.hook,
            ContestRegistry.Config({
                slots: slots,
                startEpoch: vm.envOr("START_EPOCH", uint256(1)), // later on a public chain: time to register
                epochsPerDay: vm.envOr("EPOCHS_PER_DAY", uint256(24)),
                capital: 1e18,
                entryStake: vm.envOr("ENTRY_STAKE", uint256(0.01 ether)),
                minWidth: minWidth,
                liquidityCapWad: 0.5e18,
                minDailySdWad: vm.envOr("MIN_DAILY_SD_WAD", uint256(0.005e18)), // 0.5%/day, from R2 on real prices
                checkpointDays: checkpoints,
                barsWad: bars
            })
        );

        // README §5 parameters; k = 1.28 from E4 (research/e4_bond.py).
        Settlement.Params memory params =
            Settlement.Params({zWad: 2.33e18, kWad: 1.28e18, bMinWad: 0.02e18, feeWad: 0.2e18});
        // Settlement period: 7 days by default; the demo settles daily (DEMO=1 sets VAULT_PERIOD_DAYS=1 unless given).
        uint256 periodDays = vm.envOr("VAULT_PERIOD_DAYS", vm.envOr("DEMO", false) ? uint256(1) : uint256(7));
        // A settlement period is `periodDays` season days; with short epochs (EPOCH_LENGTH) a season day is shorter.
        uint256 periodSeconds = periodDays * vm.envOr("EPOCHS_PER_DAY", uint256(24)) * uint256(epochLength);
        d.bonds = new BondManager(d.registry, IERC20(d.token1), params, periodDays, 3 days);

        d.vault = new AuditionVault(
            d.hook,
            address(d.bonds),
            AuditionVault.Config({
                baseBps: 2000,
                minWidth: int24(int256(vm.envOr("VAULT_MIN_WIDTH", uint256(600)))),
                maxTwapDeviation: 200,
                twapWindow: uint32(vm.envOr("VAULT_TWAP_WINDOW", uint256(1800))),
                maxRebalancesPerDay: 24,
                period: uint32(periodSeconds)
            })
        );
        d.hook.setVault(address(d.vault));
        d.bonds.setVault(d.vault);
    }

    /// Create the pool, grow the oracle, and seed the vault with a first deposit (only if the deployer holds tokens).
    function _pool(Deployed memory d, address deployer) internal {
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(d.token0),
            currency1: Currency.wrap(d.token1),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(d.hook))
        });
        IPoolManager(d.poolManager).initialize(key, uint160(vm.envOr("SQRT_PRICE", uint256(SQRT_PRICE_1_1))));
        d.hook.increaseObservationCardinalityNext(500);

        uint256 seed = vm.envOr("SEED_AMOUNT", uint256(1_000e18));
        if (IERC20(d.token0).balanceOf(deployer) >= seed && IERC20(d.token1).balanceOf(deployer) >= seed) {
            IERC20(d.token0).approve(address(d.vault), type(uint256).max);
            IERC20(d.token1).approve(address(d.vault), type(uint256).max);
            d.vault.deposit(seed, seed, 0);
        }
        if (d.swapRouter != address(0)) {
            IERC20(d.token0).approve(d.swapRouter, type(uint256).max);
            IERC20(d.token1).approve(d.swapRouter, type(uint256).max);
        }
    }

    function _write(Deployed memory d, uint32 epochLength) internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "epochLength", epochLength);
        vm.serializeUint(o, "deployBlock", block.number);
        vm.serializeAddress(o, "poolManager", d.poolManager);
        vm.serializeAddress(o, "token0", d.token0);
        vm.serializeAddress(o, "token1", d.token1);
        vm.serializeAddress(o, "swapRouter", d.swapRouter);
        vm.serializeAddress(o, "hook", address(d.hook));
        vm.serializeAddress(o, "vault", address(d.vault));
        vm.serializeAddress(o, "registry", address(d.registry));
        string memory json = vm.serializeAddress(o, "bondManager", address(d.bonds));
        string memory path = string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);

        console2.log("hook        ", address(d.hook));
        console2.log("vault       ", address(d.vault));
        console2.log("registry    ", address(d.registry));
        console2.log("bondManager ", address(d.bonds));
        console2.log("written to  ", path);
    }
}
