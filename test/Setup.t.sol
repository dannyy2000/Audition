// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BaseCustomAccounting} from "@openzeppelin/uniswap-hooks/base/BaseCustomAccounting.sol";
import {BaseOracleHook} from "@openzeppelin/uniswap-hooks/oracles/panoptic/BaseOracleHook.sol";

/// @notice Toolchain smoke test: deploys a v4 PoolManager, creates a pool, and reads its fee accounting.
/// Imports the base contracts Audition builds on so a broken remapping fails here first.
contract SetupTest is Test, Deployers {
    using StateLibrary for *;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        (key,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
    }

    function test_poolIsLiveAndFeeAccountingReadable() public view {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(key.toId());
        assertEq(sqrtPriceX96, SQRT_PRICE_1_1);

        (uint256 global0, uint256 global1) = manager.getFeeGrowthGlobals(key.toId());
        assertEq(global0, 0);
        assertEq(global1, 0);
    }
}
