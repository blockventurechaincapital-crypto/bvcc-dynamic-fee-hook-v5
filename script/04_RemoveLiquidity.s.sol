// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";

import {BaseScript} from "./base/BaseScript.sol";

/// @notice Removes all the liquidity of a PositionManager position, burns it and sends both
///         tokens to the signer. Within 30 minutes of the last add, the hook's early-exit
///         penalty applies.
/// @dev Set TOKEN_ID, TOKEN0 and TOKEN1. Minimum amounts are 0: for tests only.
contract RemoveLiquidityScript is BaseScript {
    function run() external {
        uint256 tokenId = vm.envUint("TOKEN_ID");

        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, uint128(0), uint128(0), new bytes(0));
        params[1] = abi.encode(currency0, currency1, deployerAddress());

        vm.startBroadcast();
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp + 3600);
        vm.stopBroadcast();
    }
}
