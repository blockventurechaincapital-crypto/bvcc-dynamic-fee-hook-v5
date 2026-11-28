// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

contract SwapScript is BaseScript {
    using CurrencyLibrary for Currency;

    function run() external {
        PoolKey memory poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: int24(int256(vm.envOr("TICK_SPACING", uint256(60)))),
            hooks: hookContract // This must match the pool
        });
        bytes memory hookData = new bytes(0);
        uint256 amountIn = vm.envOr("AMOUNT_IN", uint256(1e18)); // in wei (default 1 token)
        bool zeroForOne = vm.envOr("ZERO_FOR_ONE", true); // true: sell token0, false: sell token1
        uint256 minOut = vm.envOr("MIN_OUT", uint256(0)); // minimum output in wei; set it on mainnet
        // Selling the native coin (token0 = address(0)): send it as value instead of approving.
        uint256 value = zeroForOne && currency0.isAddressZero() ? amountIn : 0;

        vm.startBroadcast();

        // Approve the ERC20 side(s); the native coin needs no approval.
        if (!currency0.isAddressZero()) token0.approve(address(swapRouter), type(uint256).max);
        if (!currency1.isAddressZero()) token1.approve(address(swapRouter), type(uint256).max);

        // Execute swap
        swapRouter.swapExactTokensForTokens{value: value}({
            amountIn: amountIn,
            amountOutMin: minOut,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: hookData,
            receiver: deployerAddress(),
            deadline: block.timestamp + 300
        });

        vm.stopBroadcast();
    }
}
