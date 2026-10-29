// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {BVCCDynamicFeeHook} from "../src/BVCCDynamicFeeHook.sol";

/// @notice Mines the address and deploys the BVCC Dynamic Fee Hook.
/// @dev Set HOOK_ADMIN to the address that receives every admin role.
contract DeployHookScript is BaseScript {
    function run() public {
        address admin = vm.envAddress("HOOK_ADMIN");

        // Hook contracts must have their permission flags encoded in the address.
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        // Mine a salt that produces a hook address with the correct flags.
        bytes memory constructorArgs = abi.encode(poolManager, admin);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(BVCCDynamicFeeHook).creationCode, constructorArgs);

        // Deploy the hook using CREATE2.
        vm.startBroadcast();
        BVCCDynamicFeeHook hook = new BVCCDynamicFeeHook{salt: salt}(poolManager, admin);
        vm.stopBroadcast();

        require(address(hook) == hookAddress, "DeployHookScript: Hook Address Mismatch");
    }
}
