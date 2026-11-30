// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AuditionHook} from "../../src/AuditionHook.sol";
import {AuditionVault} from "../../src/AuditionVault.sol";

/// @notice Deploys the Audition stack for tests: hook (at an address with the right permission bits), vault,
/// and a 0.3% pool, then makes a first deposit.
abstract contract AuditionSetup is Test, Deployers {
    using StateLibrary for *;

    uint160 internal constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG
    );

    AuditionHook hook;
    AuditionVault vault;
    PoolId id;

    function _deployAudition(int24 grid, uint32 epochLength, uint256 deposit0, uint256 deposit1) internal {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        address hookAddress = address(HOOK_FLAGS ^ (uint160(0x4444) << 144));
        deployCodeTo(
            "src/AuditionHook.sol:AuditionHook",
            abi.encode(manager, grid, int24(9116), epochLength, address(this)),
            hookAddress
        );
        hook = AuditionHook(hookAddress);
        vault = new AuditionVault(hook, _governor(), _vaultConfig());
        hook.setVault(address(vault));
        _afterVault();

        (key, id) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        _approveVault(address(this));
        vault.deposit(deposit0, deposit1, 0);
    }

    /// @dev Who appoints the vault's manager. Tests that need a real bond manager override this.
    function _governor() internal virtual returns (address) {
        return address(this);
    }

    function _afterVault() internal virtual {}

    /// @dev When the test contract itself is the vault's governor: no bond, so no capacity limit.
    function capacity() external pure returns (uint256) {
        return type(uint256).max;
    }

    function _vaultConfig() internal pure virtual returns (AuditionVault.Config memory) {
        return AuditionVault.Config({
            baseBps: 2000, // 20% stays full range after a rebalance
            minWidth: 600,
            maxTwapDeviation: 200,
            twapWindow: 1800,
            maxRebalancesPerDay: 24,
            period: 7 days
        });
    }

    function _approveVault(address who) internal {
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _fund(address who, uint256 amount) internal {
        deal(Currency.unwrap(currency0), who, amount);
        deal(Currency.unwrap(currency1), who, amount);
        _approveVault(who);
    }

    function _price() internal view returns (uint160 p) {
        (p,,,) = manager.getSlot0(key.toId());
    }

    function _swapTo(PoolKey memory k, uint160 target) internal {
        (uint160 p,,,) = manager.getSlot0(k.toId());
        if (p == target) return;
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: target < p, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _swapToTick(int24 tick) internal {
        _swapTo(key, TickMath.getSqrtPriceAtTick(tick));
    }
}
