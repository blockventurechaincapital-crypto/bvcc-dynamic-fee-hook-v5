// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Script.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {BVCCDynamicFeeHook} from "../src/BVCCDynamicFeeHook.sol";

/// @notice Mines the address and deploys the BVCC Dynamic Fee Hook.
/// @dev Set HOOK_ADMIN to the address that receives every admin role.
///      The hook links two external libraries (BVCCFeeGovernance, BVCCLiquidityGuard). With
///      --broadcast, forge deploys them first from the sender and links their addresses into
///      the hook bytecode, so the mined address matches the deployed one.
contract DeployHookScript is BaseScript {
    function run() public {
        address admin = vm.envAddress("HOOK_ADMIN");

        // Every permission the hook uses must be encoded in the low bits of its address.
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );

        // Mine a salt that produces a hook address with exactly these flags.
        bytes memory constructorArgs = abi.encode(poolManager, admin);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(BVCCDynamicFeeHook).creationCode, constructorArgs);

        // Deploy the hook using CREATE2.
        vm.startBroadcast();
        BVCCDynamicFeeHook hook = new BVCCDynamicFeeHook{salt: salt}(poolManager, admin);
        vm.stopBroadcast();

        require(address(hook) == hookAddress, "DeployHookScript: Hook Address Mismatch");

        console2.log("PoolManager:", address(poolManager));
        console2.log("Hook:", address(hook));
        console2.log("Admin:", admin);
    }
}
