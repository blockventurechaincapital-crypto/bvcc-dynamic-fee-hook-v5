// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice Local Anvil or a testnet only: deploys two test tokens and mints them to the sender.
contract DeployTokensScript is Script {
    function run() public {
        uint256 id = block.chainid;
        // Anvil, Unichain Sepolia, Ethereum Sepolia, Base Sepolia, Arbitrum Sepolia.
        require(id == 31337 || id == 1301 || id == 11155111 || id == 84532 || id == 421614, "Testnet only");

        vm.startBroadcast();
        MockERC20 a = new MockERC20("Token A", "TKA", 18);
        MockERC20 b = new MockERC20("Token B", "TKB", 18);
        a.mint(msg.sender, 1_000_000 ether);
        b.mint(msg.sender, 1_000_000 ether);
        vm.stopBroadcast();

        console2.log("TOKEN0:", address(a));
        console2.log("TOKEN1:", address(b));
    }
}
