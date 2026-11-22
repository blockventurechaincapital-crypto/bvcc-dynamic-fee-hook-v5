// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BVCCDynamicFeeHook} from "../src/BVCCDynamicFeeHook.sol";

contract BVCCDynamicFeeHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    BVCCDynamicFeeHook hook;
    address admin = address(0x1);
    address user1 = address(0x2);
    address user2 = address(0x3);

    function setUp() public {
        // Deploy v4-core
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // Deploy hook to address with correct flags
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG |
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );

        address hookAddress = address(flags);

        deployCodeTo(
            "BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook",
            abi.encode(manager, admin),
            hookAddress
        );
        hook = BVCCDynamicFeeHook(payable(hookAddress));
        // v5 anti-JIT: these tests use 120-240 tick ranges; the default minimum is 400. Lower it
        // to the smallest allowed value so the existing economics stay unchanged.
        vm.prank(admin);
        hook.setMinRangeWidth(100);

        // Initialize pool with hook
        (key,) = initPool(
            currency0,
            currency1,
            hook,
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            SQRT_PRICE_1_1
        );

        // Add liquidity
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: 10 ether,
                salt: bytes32(0)
            }),
            ZERO_BYTES
        );
    }

    // ============ DEPLOYMENT TESTS ============

    function test_HookDeployed() public view {
        assertEq(hook.getPoolBaseFee(key), 2500);
    }

    function test_AdminRolesAssigned() public view {
        assertTrue(hook.hasRole(hook.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(hook.hasRole(hook.FEE_MANAGER_ROLE(), admin));
        assertTrue(hook.hasRole(hook.HOOK_FEE_MANAGER_ROLE(), admin));
        assertTrue(hook.hasRole(hook.PAUSE_MANAGER_ROLE(), admin));
    }

    // ============ FEE CONFIGURATION TESTS ============

    function test_SetDefaultBaseFee() public {
        vm.prank(admin);
        hook.scheduleDefaultBaseFee(500);
        assertEq(hook.getPoolBaseFee(key), 2500, "not before 6 h");
        vm.warp(block.timestamp + 6 hours);
        vm.prank(admin);
        hook.executeDefaultBaseFee();
        assertEq(hook.getPoolBaseFee(key), 500);
    }

    function test_SetDefaultBaseFee_RevertIfTooHigh() public {
        vm.prank(admin);
        vm.expectRevert("Base fee out of range");
        hook.scheduleDefaultBaseFee(20_001);
    }

    function test_SetDefaultBaseFee_RevertIfZero() public {
        vm.prank(admin);
        vm.expectRevert("Base fee out of range");
        hook.scheduleDefaultBaseFee(0);
    }

    function test_SetDefaultBaseFee_RevertIfNotAdmin() public {
        vm.prank(user1);
        vm.expectRevert("Only admin");
        hook.scheduleDefaultBaseFee(500);
    }

    // ============ GAS MULTIPLIERS ============

    /// Gas multipliers cannot go below x5.6, the largest dynamic multiplier.
    function test_GasMultipliersHaveFloor() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("Min x5.6"));
        hook.setEmergencyMultipliers(55_999, 65_000, 75_000);
        hook.setEmergencyMultipliers(56_000, 60_000, 70_000);
        vm.stopPrank();
    }

    // ============ SECURITY LIMITS TESTS ============

    function test_SecurityLimits() public view {
        assertEq(hook.MAX_BASE_FEE(), 20_000); // v5: base fee 0.01 %-2 %
        assertEq(hook.MAX_FINAL_FEE(), 68_181);
        assertEq(hook.MAX_SWAPPER_FEE(), 75_000);
        // At max F the swapper's total stays within 7.5 %.
        assertLe(uint256(hook.MAX_FINAL_FEE()) * 9 / 10 + uint256(hook.MAX_FINAL_FEE()) / 5, hook.MAX_SWAPPER_FEE());
        assertEq(hook.REPEAT_PENALTY_FEE(), 25_000);
        assertEq(hook.COOLDOWN_SECONDS(), 300);
    }

    // ============ PAUSE CONTROL TESTS ============

    function test_PauseDynamicFees() public {
        vm.prank(admin);
        hook.pauseDynamicFees(key);

        // Verify via getPoolStats that dynamic fees behavior changed
        (,bool dynamicEnabled,,,,, ) = hook.getPoolStats(key);
        assertTrue(dynamicEnabled); // enabled flag stays true, but pausedDynamicFees is set
    }

    function test_EmergencyModeKeepsEnabledAndTurnsDynamicOff() public {
        vm.prank(admin);
        hook.activateEmergencyMode(key);
        assertTrue(hook.emergencyMode(key.toId()));
        (,bool dynamicEnabled,,,,, ) = hook.getPoolStats(key);
        assertTrue(dynamicEnabled, "configuration untouched");
        assertFalse(_dynamicActive(key), "dynamic fee off during emergency");
    }

    // ============ SWAP TESTS ============

    function test_SwapExecutesSuccessfully() public {
        bool zeroForOne = true;
        int256 amountSpecified = -0.001 ether;

        swap(key, zeroForOne, amountSpecified, ZERO_BYTES);
    }

    function test_SwapBothDirections() public {
        // Swap token0 -> token1
        swap(key, true, -0.001 ether, ZERO_BYTES);

        // Swap token1 -> token0
        swap(key, false, -0.001 ether, ZERO_BYTES);
    }

    // ============ NETWORK CONFIG TESTS ============

    function test_GetCurrentNetworkConfig() public view {
        BVCCDynamicFeeHook.NetworkConfig memory config = _net();

        // Default config for unknown chain
        assertTrue(config.normalGasThreshold > 0);
        assertTrue(config.highGasThreshold > config.normalGasThreshold);
        assertTrue(config.veryHighGasThreshold > config.highGasThreshold);
    }

    function test_SetNetworkGasThresholds() public {
        vm.prank(admin);
        hook.setNetworkGasThresholds(2 gwei, 5 gwei, 10 gwei);

        BVCCDynamicFeeHook.NetworkConfig memory config = _net();

        assertEq(config.normalGasThreshold, 2 gwei);
        assertEq(config.highGasThreshold, 5 gwei);
        assertEq(config.veryHighGasThreshold, 10 gwei);
    }

    function test_SetNetworkGasThresholds_RevertIfInvalid() public {
        vm.prank(admin);
        vm.expectRevert("Invalid thresholds");
        hook.setNetworkGasThresholds(5 gwei, 3 gwei, 10 gwei);
    }

    // ============ POOL STATS TESTS ============

    function test_GetPoolStats() public view {
        (
            uint24 baseFee,
            bool dynamicEnabled,
            uint256 volume24h,
            bool usingPreciseData,
            uint256 snapshotCount,
            uint256 currentGas,
            string memory gasLevel
        ) = hook.getPoolStats(key);

        assertEq(baseFee, 2500);
        assertTrue(dynamicEnabled);
        assertEq(volume24h, 0);
        assertFalse(usingPreciseData);
        assertEq(snapshotCount, 0);
        assertTrue(currentGas >= 0);
        assertTrue(bytes(gasLevel).length > 0);
    }

    // ============ QUOTE TESTS ============

    function test_QuoteSwapFee() public view {
        (uint24 finalFee, uint24 lpFeePpm, uint256 hookPpm, uint256 totalPpm, uint24 cooldown, uint24 reversal) =
            hook.quoteSwapFee(key, user1, true);
        assertTrue(finalFee > 0);
        // Test clock starts near 0, so the 300 s cooldown window still covers a never-seen swapper.
        assertEq(finalFee, 2500 + cooldown, "no snapshots yet: base x1 + cooldown");
        assertEq(reversal, 0, "no move yet");
        assertEq(totalPpm, uint256(lpFeePpm) + hookPpm, "total = LP + hook");
        assertTrue(_dynamicActive(key));
    }

    /// @dev networkConfigs(chainid) as a struct.
    function _net() internal view returns (BVCCDynamicFeeHook.NetworkConfig memory n) {
        (bool ok, bytes memory d) =
            address(hook).staticcall(abi.encodeWithSignature("networkConfigs(uint256)", block.chainid));
        require(ok, "networkConfigs");
        n = abi.decode(d, (BVCCDynamicFeeHook.NetworkConfig));
    }

    /// @dev Dynamic fee active at normal gas: enabled, not paused, no emergency (was previewFee's flag).
    function _dynamicActive(PoolKey memory k) internal view returns (bool) {
        (bool ok, bytes memory d) =
            address(hook).staticcall(abi.encodeWithSignature("dynamicConfigs(bytes32)", PoolId.unwrap(k.toId())));
        require(ok, "dynamicConfigs");
        (bool enabled, bool paused) = abi.decode(d, (bool, bool));
        return enabled && !paused && !hook.emergencyMode(k.toId());
    }
}
