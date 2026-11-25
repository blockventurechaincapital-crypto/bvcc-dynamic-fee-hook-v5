// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
import {AddressConstants} from "hookmate/constants/AddressConstants.sol";

import {Deployers} from "test/utils/Deployers.sol";

/// @notice Shared configuration between scripts
contract BaseScript is Script, Deployers {

    /////////////////////////////////////
    // --- Configured with environment variables ---
    // TOKEN0, TOKEN1: pool tokens (address(0) for the native token)
    // HOOK_ADDRESS:   the deployed BVCC hook
    // POOL_MANAGER, POSITION_MANAGER, SWAP_ROUTER: optional overrides of the Uniswap v4
    //                 contracts (for example the local ones from script/testing/00_DeployV4)
    /////////////////////////////////////
    IERC20 internal token0;
    IERC20 internal token1;
    IHooks internal hookContract;

    Currency immutable currency0;
    Currency immutable currency1;

    constructor() {
        token0 = IERC20(vm.envOr("TOKEN0", address(0)));
        token1 = IERC20(vm.envOr("TOKEN1", address(0)));
        hookContract = IHooks(vm.envOr("HOOK_ADDRESS", address(0)));

        // Make sure artifacts are available, either deploy or configure.
        deployArtifacts();

        (currency0, currency1) = getCurrencies();

        vm.label(address(permit2), "Permit2");
        vm.label(address(poolManager), "V4PoolManager");
        vm.label(address(positionManager), "V4PositionManager");
        vm.label(address(swapRouter), "V4SwapRouter");

        vm.label(address(token0), "Currency0");
        vm.label(address(token1), "Currency1");

        vm.label(address(hookContract), "HookContract");
    }

    function _etch(address target, bytes memory bytecode) internal override {
        if (block.chainid == 31337) {
            vm.rpc("anvil_setCode", string.concat('["', vm.toString(target), '",', '"', vm.toString(bytecode), '"]'));
        } else {
            revert("Unsupported etch on this network");
        }
    }

    function deployPoolManager() internal override {
        address a = vm.envOr("POOL_MANAGER", address(0));
        if (a != address(0)) poolManager = IPoolManager(a);
        else super.deployPoolManager();
    }

    function deployPositionManager() internal override {
        address a = vm.envOr("POSITION_MANAGER", address(0));
        if (a != address(0)) positionManager = IPositionManager(a);
        else super.deployPositionManager();
    }

    function deployRouter() internal override {
        address a = vm.envOr("SWAP_ROUTER", address(0));
        if (a != address(0)) swapRouter = IUniswapV4Router04(payable(a));
        else super.deployRouter();
    }

    /// @dev Both tokens unset (hook deployment only): no pool currencies.
    function getCurrencies() internal view returns (Currency, Currency) {
        if (address(token0) == address(0) && address(token1) == address(0)) {
            return (Currency.wrap(address(0)), Currency.wrap(address(0)));
        }
        require(address(token0) != address(token1), "TOKEN0 == TOKEN1");

        if (token0 < token1) {
            return (Currency.wrap(address(token0)), Currency.wrap(address(token1)));
        } else {
            return (Currency.wrap(address(token1)), Currency.wrap(address(token0)));
        }
    }

    /// @dev The account that signs the transactions: the first wallet given to forge
    ///      (--private-key, --account, ...) or else --sender. Read inside run(), where msg.sender
    ///      is the script sender (in the constructor it is forge's default sender).
    function deployerAddress() internal returns (address) {
        address[] memory wallets = vm.getWallets();

        if (wallets.length > 0) {
            return wallets[0];
        } else {
            return msg.sender;
        }
    }
}
