// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice A chain outside the built-in list has no gas tiers (normal gas) until the admin
///         sets its thresholds. Listed chains keep their tiers.
contract BVCCNetworkGasTest is Test, Deployers {
    BVCCDynamicFeeHook internal hook;
    PoolKey internal pk;
    address internal admin = address(0xA11CE);

    function _deployOn(uint256 chainId) internal {
        vm.chainId(chainId);
        vm.warp(1_000_000);
        vm.txGasPrice(1 gwei);
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(manager, admin), address(flags));
        hook = BVCCDynamicFeeHook(payable(address(flags)));
        (pk,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        vm.warp(block.timestamp + 5 minutes + 1); // past the launch fee
    }

    /// @dev networkConfigs(chainid) as a struct.
    function _net() internal view returns (BVCCDynamicFeeHook.NetworkConfig memory n) {
        (bool ok, bytes memory d) =
            address(hook).staticcall(abi.encodeWithSignature("networkConfigs(uint256)", block.chainid));
        require(ok, "networkConfigs");
        n = abi.decode(d, (BVCCDynamicFeeHook.NetworkConfig));
    }

    function _fee(uint256 gasPrice) internal returns (uint24 f, string memory level) {
        vm.txGasPrice(gasPrice);
        uint24 rev;
        (f,,,,, rev) = hook.quoteSwapFee(pk, address(0xFEE5), true);
        f -= rev; // F before the reversal surcharge (exact below the cap)
        (,,,,,, level) = hook.getPoolStats(pk);
        vm.txGasPrice(1 gwei);
    }

    function test_NetworkGas_unlistedChainChargesNormalFeeAtAnyGas() public {
        _deployOn(999_999);
        assertFalse(_net().isConfigured);
        (uint24 normal,) = _fee(1 gwei);
        assertEq(normal, 2500);
        for (uint256 g = 5 gwei; g <= 1000 gwei; g *= 3) {
            (uint24 f, string memory level) = _fee(g);
            assertEq(f, normal, "gas does not change F on an unconfigured chain");
            assertEq(keccak256(bytes(level)), keccak256("NORMAL"));
        }
    }

    /// The same real swap gives the same output at 1 and 100 gwei.
    function test_NetworkGas_unlistedChainSameSwapOutputAtHighGas() public {
        _deployOn(999_999);
        uint256 snap = vm.snapshotState();
        BalanceDelta low = swap(pk, true, -int256(1 ether), ZERO_BYTES);
        assertTrue(vm.revertToState(snap));
        vm.txGasPrice(100 gwei);
        (,,, uint256 total,,) = hook.quoteSwapFee(pk, address(this), true);
        assertEq(total, 2750);
        BalanceDelta high = swap(pk, true, -int256(1 ether), ZERO_BYTES);
        assertEq(high.amount1(), low.amount1());
        assertEq(high.amount0(), low.amount0());
    }

    function test_NetworkGas_adminThresholdsTurnTiersOn() public {
        _deployOn(999_999);
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        assertTrue(_net().isConfigured);
        (uint24 f0,) = _fee(5 gwei);
        (uint24 f1,) = _fee(5 gwei + 1);
        (uint24 f2,) = _fee(10 gwei + 1);
        (uint24 f3,) = _fee(20 gwei + 1);
        assertEq(f0, 2500);
        assertEq(f1, 14_000); // x5.6
        assertEq(f2, 16_250); // x6.5
        assertEq(f3, 18_750); // x7.5
    }

    function test_NetworkGas_multipliersAloneDoNotTurnTiersOn() public {
        _deployOn(999_999);
        vm.prank(admin);
        hook.setEmergencyMultipliers(60000, 70000, 80000);
        assertFalse(_net().isConfigured);
        (uint24 f,) = _fee(100 gwei);
        assertEq(f, 2500);
    }

    function test_NetworkGas_onlyAdminSetsThresholds(address caller) public {
        _deployOn(999_999);
        vm.assume(caller != admin);
        vm.prank(caller);
        vm.expectRevert();
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        assertFalse(_net().isConfigured);
    }

    /// Chain id changed after deployment (fork): empty entry. Thresholds alone mark it configured
    /// but with no multipliers it stays at normal gas, never at fee 0.
    function test_NetworkGas_forkedChainThresholdsWithoutMultipliersStayNormal() public {
        _deployOn(1);
        vm.chainId(424_242);
        (uint24 normal,) = _fee(1 gwei);
        assertGt(normal, 0);
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        (uint24 f,) = _fee(100 gwei);
        assertEq(f, normal);
    }

    function test_NetworkGas_listedChainsKeepTiers() public {
        uint256[9] memory ids = [uint256(1), 56, 42161, 8453, 10, 137, 130, 4663, 59144];
        for (uint256 i; i < ids.length; ++i) {
            _deployOn(ids[i]);
            BVCCDynamicFeeHook.NetworkConfig memory n = _net();
            assertTrue(n.isConfigured);
            (uint24 lo,) = _fee(n.normalGasThreshold);
            (uint24 hi,) = _fee(n.veryHighGasThreshold + 1);
            assertEq(lo, 2500);
            assertEq(hi, 18_750, "extreme tier on a listed chain");
        }
    }

    function test_NetworkGas_unichainAndRobinhoodUseArbitrumTiers() public {
        uint256[3] memory ids = [uint256(42161), 130, 4663];
        for (uint256 i; i < ids.length; ++i) {
            _deployOn(ids[i]);
            BVCCDynamicFeeHook.NetworkConfig memory n = _net();
            assertEq(n.normalGasThreshold, 0.5 gwei);
            assertEq(n.highGasThreshold, 1 gwei);
            assertEq(n.veryHighGasThreshold, 3 gwei);
            _checkTiers(0.5 gwei, 1 gwei, 3 gwei);
        }
    }

    function test_NetworkGas_lineaUsesArbitrumTiersTimesTwo() public {
        _deployOn(59144);
        BVCCDynamicFeeHook.NetworkConfig memory n = _net();
        assertTrue(n.isConfigured);
        assertEq(n.normalGasThreshold, 1 gwei);
        assertEq(n.highGasThreshold, 2 gwei);
        assertEq(n.veryHighGasThreshold, 6 gwei);
        _checkTiers(1 gwei, 2 gwei, 6 gwei);
    }

    function _checkTiers(uint256 t0, uint256 t1, uint256 t2) internal {
        (uint24 f,) = _fee(t0);
        assertEq(f, 2500, "normal");
        (f,) = _fee(t0 + 1);
        assertEq(f, 14_000, "high x5.6");
        (f,) = _fee(t1);
        assertEq(f, 14_000, "high at its top");
        (f,) = _fee(t1 + 1);
        assertEq(f, 16_250, "very high x6.5");
        (f,) = _fee(t2);
        assertEq(f, 16_250, "very high at its top");
        (f,) = _fee(t2 + 1);
        assertEq(f, 18_750, "extreme x7.5");
    }
}
