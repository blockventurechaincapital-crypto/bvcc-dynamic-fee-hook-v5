// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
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

/// @notice Recovery of tokens or ETH sent to the hook directly, and the unpause functions.
contract BVCCAdminRecoveryTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    event HookFeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event NativeFeesWithdrawn(address indexed to, uint256 amount);
    event PoolDynamicFeesPaused(PoolId indexed poolId);
    event PoolDynamicFeesUnpaused(PoolId indexed poolId);
    event PoolEmergencyFeesPaused(PoolId indexed poolId);
    event PoolEmergencyFeesUnpaused(PoolId indexed poolId);

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    address internal stranger = address(0xBAD);
    address payable internal treasury = payable(address(0x7EA5));
    MockERC20 internal tokA;
    MockERC20 internal tokB;
    PoolKey internal pk;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);
        vm.txGasPrice(1 gwei);
        deployFreshManagerAndRouters();

        tokA = new MockERC20("A", "A", 18);
        tokB = new MockERC20("B", "B", 18);
        address[3] memory spenders = [address(swapRouter), address(modifyLiquidityRouter), address(manager)];
        for (uint256 i; i < 3; i++) {
            tokA.approve(spenders[i], type(uint256).max);
            tokB.approve(spenders[i], type(uint256).max);
        }
        tokA.mint(address(this), 1e30);
        tokB.mint(address(this), 1e30);
        (currency0, currency1) = address(tokA) < address(tokB)
            ? (Currency.wrap(address(tokA)), Currency.wrap(address(tokB)))
            : (Currency.wrap(address(tokB)), Currency.wrap(address(tokA)));

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(manager, admin), address(flags));
        hook = BVCCDynamicFeeHook(payable(address(flags)));
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        (pk,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        vm.warp(block.timestamp + 5 minutes + 1); // past the launch fee
    }

    function _flags() internal view returns (bool pausedDynamic, bool pausedEmergency) {
        (bool ok, bytes memory data) =
            address(hook).staticcall(abi.encodeWithSignature("dynamicConfigs(bytes32)", PoolId.unwrap(pk.toId())));
        require(ok, "dynamicConfigs");
        (, pausedDynamic,, pausedEmergency) = abi.decode(data, (bool, bool, bool, bool));
    }

    /// F for a fresh user (no cooldown, no reversal).
    function _quoteF() internal view returns (uint24 f) {
        (f,,,,,) = hook.quoteSwapFee(pk, address(0xF00D), true);
    }

    /// 1. ETH sent to the hook by mistake: getNativeBalance shows it and the role recovers it.
    function test_Recovery_withdrawNativeAndBalance() public {
        assertEq(hook.getNativeBalance(), 0);
        (bool sent,) = address(hook).call{value: 1 ether}("");
        assertTrue(sent);
        assertEq(hook.getNativeBalance(), 1 ether);

        vm.prank(stranger);
        vm.expectRevert();
        hook.withdrawNative(treasury, 1 ether);

        vm.startPrank(admin);
        vm.expectRevert(bytes("Invalid recipient"));
        hook.withdrawNative(payable(address(0)), 1 ether);
        vm.expectRevert(bytes("Zero amount"));
        hook.withdrawNative(treasury, 0);
        vm.expectRevert(bytes("Low native balance"));
        hook.withdrawNative(treasury, 1 ether + 1);

        vm.expectEmit(true, false, false, true, address(hook));
        emit NativeFeesWithdrawn(treasury, 0.4 ether);
        hook.withdrawNative(treasury, 0.4 ether);
        hook.withdrawNative(treasury, 0.6 ether);
        vm.stopPrank();

        assertEq(treasury.balance, 1 ether);
        assertEq(hook.getNativeBalance(), 0);
    }

    /// 2. Tokens sent to the hook by mistake: the role recovers them.
    function test_Recovery_withdrawHookFees() public {
        tokA.transfer(address(hook), 500e18);

        vm.prank(stranger);
        vm.expectRevert();
        hook.withdrawHookFees(address(tokA), treasury, 500e18);

        vm.startPrank(admin);
        vm.expectRevert(bytes("Use withdrawNative"));
        hook.withdrawHookFees(address(0), treasury, 1);
        vm.expectRevert(bytes("Invalid recipient"));
        hook.withdrawHookFees(address(tokA), address(0), 1);
        vm.expectRevert(bytes("Zero amount"));
        hook.withdrawHookFees(address(tokA), treasury, 0);
        vm.expectRevert(bytes("Insufficient balance"));
        hook.withdrawHookFees(address(tokA), treasury, 500e18 + 1);

        vm.expectEmit(true, true, false, true, address(hook));
        emit HookFeesWithdrawn(address(tokA), treasury, 500e18);
        hook.withdrawHookFees(address(tokA), treasury, 500e18);
        vm.stopPrank();

        assertEq(tokA.balanceOf(treasury), 500e18);
        assertEq(tokA.balanceOf(address(hook)), 0);
    }

    /// 3. Recovering direct transfers does not touch the hook fees kept as PoolManager claims.
    function test_Recovery_doesNotTouchClaimFees() public {
        swap(pk, true, -int256(1 ether), ZERO_BYTES); // exact-input: fee accrued as claims
        address feeToken = Currency.unwrap(currency1);
        uint256 accrued = hook.accruedInputClaimFees(feeToken);
        assertGt(accrued, 0);

        MockERC20(feeToken).transfer(address(hook), 7e18);
        vm.prank(admin);
        hook.withdrawHookFees(feeToken, treasury, 7e18);

        assertEq(hook.accruedInputClaimFees(feeToken), accrued, "claims untouched");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), accrued);
        vm.prank(admin);
        vm.expectRevert(bytes("Insufficient balance"));
        hook.withdrawHookFees(feeToken, treasury, 1); // claims are not an ERC20 balance
    }

    /// 4. Pause and unpause the dynamic fee: flag, events and role.
    function test_Recovery_unpauseDynamicFees() public {
        vm.prank(stranger);
        vm.expectRevert();
        hook.unpauseDynamicFees(pk);

        vm.startPrank(admin);
        vm.expectEmit(true, false, false, false, address(hook));
        emit PoolDynamicFeesPaused(pk.toId());
        hook.pauseDynamicFees(pk);
        (bool pausedDynamic,) = _flags();
        assertTrue(pausedDynamic);

        vm.expectEmit(true, false, false, false, address(hook));
        emit PoolDynamicFeesUnpaused(pk.toId());
        hook.unpauseDynamicFees(pk);
        vm.stopPrank();
        (pausedDynamic,) = _flags();
        assertFalse(pausedDynamic);
    }

    /// 5. Pause and unpause the gas surcharge: at extreme gas the fee drops to the dynamic fee
    ///    while paused and returns to base x 7.5 (capped at base + 2 %) after unpausing.
    function test_Recovery_unpauseEmergencyFees() public {
        vm.txGasPrice(50 gwei); // extreme
        uint24 base = hook.getPoolBaseFee(pk);
        uint24 extreme = _quoteF();
        uint256 want = uint256(base) * 75_000 / 10_000;
        if (want > uint256(base) + 20_000) want = uint256(base) + 20_000;
        assertEq(extreme, want, "extreme gas fee");

        vm.prank(stranger);
        vm.expectRevert();
        hook.unpauseEmergencyFees(pk);

        vm.startPrank(admin);
        vm.expectEmit(true, false, false, false, address(hook));
        emit PoolEmergencyFeesPaused(pk.toId());
        hook.pauseEmergencyFees(pk);
        (, bool pausedEmergency) = _flags();
        assertTrue(pausedEmergency);
        assertEq(_quoteF(), base, "paused: dynamic fee (x1 on a fresh pool)");

        vm.expectEmit(true, false, false, false, address(hook));
        emit PoolEmergencyFeesUnpaused(pk.toId());
        hook.unpauseEmergencyFees(pk);
        vm.stopPrank();
        (, pausedEmergency) = _flags();
        assertFalse(pausedEmergency);
        assertEq(_quoteF(), extreme, "unpaused: gas surcharge back");
    }
}
