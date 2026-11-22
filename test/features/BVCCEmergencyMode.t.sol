// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice Emergency mode keeps the pool working with base fee + hook fee
///         (no dynamic fee, no anti-bot, no high-gas fees), the hook fee cannot be paused,
///         and ending emergency mode returns the pool to exactly its previous state.
contract BVCCEmergencyModeTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant CORE_SWAP_TOPIC =
        keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    address internal pauser = address(0xFA51);
    address internal feeManager = address(0xFEE1);
    address internal user = address(0xC0FFEE);
    PoolKey internal pk;
    PoolId internal pid;
    uint256 internal bn = 100;
    uint256 internal ts = 1_000_000;

    function setUp() public {
        vm.warp(ts);
        vm.roll(bn);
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
        vm.startPrank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei); // test chain is not in the built-in list
        hook.grantRole(hook.PAUSE_MANAGER_ROLE(), pauser);
        hook.grantRole(hook.FEE_MANAGER_ROLE(), feeManager);
        vm.stopPrank();

        (pk, pid) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        MockERC20(Currency.unwrap(currency0)).mint(user, 1000 ether);
        MockERC20(Currency.unwrap(currency1)).mint(user, 1000 ether);
        vm.startPrank(user);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ helpers

    function _advance(uint256 blocks, uint256 secs) internal {
        bn += blocks;
        ts += secs;
        vm.roll(bn);
        vm.warp(ts);
    }

    /// @dev Raw ABI of the stored config; equal bytes = identical state.
    /// @dev Dynamic fee active at normal gas: enabled, not paused, no emergency (was previewFee's flag).
    function _dynamicActive(PoolKey memory k) internal view returns (bool) {
        (bool ok, bytes memory d) =
            address(hook).staticcall(abi.encodeWithSignature("dynamicConfigs(bytes32)", PoolId.unwrap(k.toId())));
        require(ok, "dynamicConfigs");
        (bool enabled, bool paused) = abi.decode(d, (bool, bool));
        return enabled && !paused && !hook.emergencyMode(k.toId());
    }

    function _configBytes() internal view returns (bytes memory data) {
        bool ok;
        (ok, data) = address(hook).staticcall(abi.encodeWithSignature("dynamicConfigs(bytes32)", pid));
        assertTrue(ok);
    }

    function _coreFee(Vm.Log[] memory entries) internal view returns (uint24 fee) {
        bool found;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].emitter != address(manager) || entries[i].topics[0] != CORE_SWAP_TOPIC) continue;
            (,,,,, fee) = abi.decode(entries[i].data, (int128, int128, uint160, uint128, int24, uint24));
            found = true;
        }
        assertTrue(found, "core Swap event");
    }

    /// @dev Exact-input swap as `user`; checks the quote against what was charged and returns F.
    function _swapChecked(bool zeroForOne, uint256 amountIn) internal returns (uint24 f, uint256 hookFee) {
        (uint24 qf, uint24 qlp, uint256 qhook,,,) = hook.quoteSwapFee(pk, user, zeroForOne);
        MockERC20 tout = MockERC20(Currency.unwrap(zeroForOne ? currency1 : currency0));
        uint256 hookBefore = hook.accruedInputClaimFees(address(tout)); // fee kept as claims
        uint256 outBefore = tout.balanceOf(user);
        vm.recordLogs();
        vm.prank(user, user);
        swap(pk, zeroForOne, -int256(amountIn), ZERO_BYTES);
        assertEq(_coreFee(vm.getRecordedLogs()), qlp, "LP fee = quote");
        hookFee = hook.accruedInputClaimFees(address(tout)) - hookBefore;
        uint256 out = tout.balanceOf(user) - outBefore;
        assertEq(hookFee, (out + hookFee) * qhook / 1e6, "hook fee = quote");
        f = qf;
    }

    function _base() internal view returns (uint24) {
        return hook.getPoolBaseFee(pk);
    }

    // ------------------------------------------------------------------ emergency behaviour

    /// Ending emergency mode brings the pool back exactly as it was.
    function test_Emergency_deactivateRestoresDynamicFee() public {
        bool activeBefore = _dynamicActive(pk);
        assertTrue(activeBefore);
        bytes memory before = _configBytes();

        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        bool activeDuring = _dynamicActive(pk);
        assertFalse(activeDuring, "dynamic off during emergency");

        vm.prank(pauser);
        hook.deactivateEmergencyMode(pk);
        bool activeAfter = _dynamicActive(pk);
        assertTrue(activeAfter, "dynamic back on");
        assertEq(keccak256(_configBytes()), keccak256(before), "config identical");
    }

    /// Swaps keep working and pay base fee + hook fee; hook fee is charged (cannot be paused).
    function test_Emergency_emergencySwapPaysBasePlusHookFee() public {
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        (uint24 f, uint256 hookFee) = _swapChecked(true, 1 ether);
        assertEq(f, _base(), "F = base fee");
        assertGt(hookFee, 0, "hook fee charged in emergency");
    }

    /// No anti-bot: same origin twice and a large reversal pay no surcharge.
    function test_Emergency_emergencyHasNoAntiBotSurcharges() public {
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        (uint24 f1,) = _swapChecked(true, 100 ether); // moves the price > 300 ticks
        (uint24 f2,) = _swapChecked(false, 50 ether); // same origin, reversal
        assertEq(f1, _base());
        assertEq(f2, _base(), "no cooldown, no reversal surcharge");
    }

    /// No high-gas emergency fees: at high gas F stays at the base fee.
    function test_Emergency_emergencyIgnoresHighGasFees() public {
        vm.txGasPrice(15 gwei); // VERY_HIGH on the default network config
        (uint24 fNormal,,,,,) = hook.quoteSwapFee(pk, user, true);
        assertGt(fNormal, _base(), "control: high gas raises F");
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        (uint24 f,) = _swapChecked(true, 1 ether);
        assertEq(f, _base(), "F = base fee at high gas");
    }

    /// Surcharges come back right after deactivation (anchors were recorded meanwhile).
    function test_Emergency_antiBotBackAfterDeactivation() public {
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        _swapChecked(true, 100 ether);
        vm.prank(pauser);
        hook.deactivateEmergencyMode(pk);
        (uint24 f,,,, uint24 cooldown, uint24 reversal) = hook.quoteSwapFee(pk, user, false);
        assertEq(cooldown, hook.REPEAT_PENALTY_FEE(), "cooldown back");
        assertGt(reversal, 0, "reversal surcharge back");
        (uint24 g,) = _swapChecked(false, 50 ether);
        assertEq(g, f);
    }

    // ------------------------------------------------------------------ exact restore

    /// Individual pauses and `enabled` set before the emergency survive it unchanged.
    function test_Emergency_previousIndividualPausesSurvive() public {
        vm.startPrank(pauser);
        hook.pauseAntiBot(pk);
        hook.pauseEmergencyFees(pk);
        vm.stopPrank();
        vm.prank(feeManager);
        hook.setPoolDynamicFeesEnabled(pk, false);
        bytes memory before = _configBytes();

        vm.startPrank(pauser);
        hook.activateEmergencyMode(pk);
        hook.deactivateEmergencyMode(pk);
        vm.stopPrank();
        assertEq(keccak256(_configBytes()), keccak256(before), "config identical");
        bool active = _dynamicActive(pk);
        assertFalse(active, "dynamic stays disabled as before");
    }

    /// Changing individual pauses during the emergency is allowed and is what remains after it.
    function test_Emergency_individualChangesDuringEmergencyAreKept() public {
        vm.startPrank(pauser);
        hook.activateEmergencyMode(pk);
        hook.pauseAntiBot(pk);
        (uint24 fDuring,,,,,) = hook.quoteSwapFee(pk, user, true);
        assertEq(fDuring, _base());
        hook.deactivateEmergencyMode(pk);
        vm.stopPrank();
        (, bool enabled, bool pausedDyn, bool pausedAnti, bool pausedEmerg) = _flags();
        assertTrue(enabled);
        assertFalse(pausedDyn);
        assertTrue(pausedAnti, "pause set during emergency kept");
        assertFalse(pausedEmerg);
    }

    function _flags() internal view returns (bool, bool, bool, bool, bool) {
        (bool enabled, bool pausedDyn, bool pausedAnti, bool pausedEmerg) =
            abi.decode(_configBytes(), (bool, bool, bool, bool));
        return (true, enabled, pausedDyn, pausedAnti, pausedEmerg);
    }

    /// Fuzz: any prior combination of flags is restored byte for byte, with swaps in between.
    function testFuzz_Emergency_exactRestore(bool enabled, bool pDyn, bool pAnti, bool pEmerg, uint8 swaps) public {
        vm.prank(feeManager);
        hook.setPoolDynamicFeesEnabled(pk, enabled);
        vm.startPrank(pauser);
        if (pDyn) hook.pauseDynamicFees(pk);
        if (pAnti) hook.pauseAntiBot(pk);
        if (pEmerg) hook.pauseEmergencyFees(pk);
        vm.stopPrank();
        bytes memory before = _configBytes();

        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        for (uint256 i; i < uint256(swaps) % 4; ++i) {
            (uint24 f,) = _swapChecked(i % 2 == 0, 1 ether);
            assertEq(f, _base(), "emergency F");
            _advance(1, 12);
        }
        vm.prank(pauser);
        hook.deactivateEmergencyMode(pk);
        assertEq(keccak256(_configBytes()), keccak256(before), "config identical");
        assertFalse(hook.emergencyMode(pid));
    }

    // ------------------------------------------------------------------ roles and lifecycle

    function test_Emergency_onlyPauseManager() public {
        vm.prank(feeManager);
        vm.expectRevert();
        hook.activateEmergencyMode(pk);
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        vm.prank(feeManager);
        vm.expectRevert();
        hook.deactivateEmergencyMode(pk);
        vm.prank(user);
        vm.expectRevert();
        hook.deactivateEmergencyMode(pk);
        assertTrue(hook.emergencyMode(pid));
    }

    /// Emergency set on a key before the pool exists survives pool creation.
    function test_Emergency_preCreationEmergencySurvivesInit() public {
        PoolKey memory k2 = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 120, IHooks(address(hook)));
        vm.prank(pauser);
        hook.activateEmergencyMode(k2);
        manager.initialize(k2, SQRT_PRICE_1_1);
        assertTrue(hook.emergencyMode(k2.toId()));
    }

    /// Emergency on one pool does not affect another.
    function test_Emergency_emergencyIsPerPool() public {
        (PoolKey memory k2,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 120, SQRT_PRICE_1_1);
        vm.prank(pauser);
        hook.activateEmergencyMode(pk);
        bool other = _dynamicActive(k2);
        assertTrue(other);
    }

}
