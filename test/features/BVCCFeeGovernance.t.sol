// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";
import {BVCCFeeGovernance} from "../../src/BVCCFeeGovernance.sol";

/// @notice v5 base fee governance and the single gas rule.
///         - The pool creator is its operator: base fee 0.01 %-2 %, 12 h delay. The admin: 6 h,
///           overrides the operator, assigns or removes it (the base fee stays), cancels.
///         - F before surcharges = min(X, base + 2 %) at every gas level, where X is the dynamic
///           fee (normal gas) or base x gas multiplier (high gas, multipliers >= x5.6). More gas
///           never charges less.
contract BVCCFeeGovernanceTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    address internal creator = address(0xC4EA);
    address internal stranger = address(0xBAD);
    address internal newOp = address(0x0E2);
    PoolKey internal pk;
    PoolId internal pid;
    uint256 internal ts = 1_000_000;

    function setUp() public {
        vm.warp(ts);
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
        // The test chain is not in the built-in list: give it the generic gas tiers.
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);

        // The creator's transaction creates the pool (tx.origin = creator).
        vm.prank(address(this), creator);
        (pk, pid) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        _warp(5 minutes); // past the launch fee
    }

    // ------------------------------------------------------------------ helpers

    function _warp(uint256 secs) internal {
        ts += secs;
        vm.warp(ts);
    }

    function _schedule(address who, uint24 fee) internal {
        vm.prank(who);
        hook.scheduleBaseFee(pk, fee);
    }

    function _setBase(uint24 fee) internal {
        _schedule(admin, fee);
        _warp(6 hours);
        vm.prank(admin);
        hook.executeBaseFee(pk);
        assertEq(hook.getPoolBaseFee(pk), fee);
    }

    function _f(uint256 gasPriceWei) internal returns (uint24 f) {
        vm.txGasPrice(gasPriceWei);
        uint24 rev;
        (f,,,,, rev) = hook.quoteSwapFee(pk, address(0xFEE5), true); // never swapped: no cooldown
        f -= rev; // F before the reversal surcharge (exact below the cap)
        vm.txGasPrice(1 gwei);
    }

    /// Moves the price ~4 % after a first snapshot, so volatility is x4 (volume stays x1).
    function _makeVolatile() internal {
        swap(pk, true, -int256(0.01 ether), ZERO_BYTES); // first snapshot at price 1
        swap(pk, true, -int256(30 ether), ZERO_BYTES);
    }

    // ------------------------------------------------------------------ operator

    function test_Gov_creatorIsOperator() public view {
        assertEq(hook.getPoolOperator(pid), creator);
        assertEq(hook.getPoolBaseFee(pk), 2500, "default base fee: 0.25 %");
    }

    function test_Gov_operatorChangeTakes12Hours() public {
        _schedule(creator, 3000);
        BVCCFeeGovernance.Pending memory p = hook.getPendingBaseFee(pid);
        assertEq(p.fee, 3000);
        assertEq(p.effectiveAt, ts + 12 hours);
        assertFalse(p.byAdmin);

        _warp(12 hours - 1);
        vm.expectRevert(bytes("Delay not elapsed"));
        vm.prank(admin);
        hook.executeBaseFee(pk);
        assertEq(hook.getPoolBaseFee(pk), 2500, "unchanged meanwhile");

        _warp(1);
        vm.prank(stranger);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.executeBaseFee(pk); // a third party cannot pick the moment
        vm.prank(creator);
        hook.executeBaseFee(pk); // the operator applies it
        assertEq(hook.getPoolBaseFee(pk), 3000);
    }

    /// After the delay, only the admin or the operator applies a change (any of the two).
    function test_Gov_onlyAdminOrOperatorExecutes() public {
        _schedule(creator, 3000);
        _warp(12 hours);
        vm.prank(stranger);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.executeBaseFee(pk);
        vm.prank(admin);
        hook.executeBaseFee(pk); // the admin may apply the operator's change
        assertEq(hook.getPoolBaseFee(pk), 3000);

        vm.prank(admin);
        hook.scheduleDefaultBaseFee(700);
        _warp(6 hours);
        vm.prank(stranger);
        vm.expectRevert(bytes("Only admin"));
        hook.executeDefaultBaseFee();
        vm.prank(creator);
        vm.expectRevert(bytes("Only admin"));
        hook.executeDefaultBaseFee();
    }

    /// The admin reserves a pool for a project before it exists. Whoever creates
    /// it (here a front-runner) does not become its operator.
    function test_Gov_adminReservationSurvivesCreation() public {
        address project = address(0x9A0);
        address squatter = address(0xBAD);
        PoolKey memory k2 = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.prank(admin);
        hook.setOperator(k2, project);

        vm.prank(squatter, squatter);
        manager.initialize(k2, SQRT_PRICE_1_1);
        assertEq(hook.getPoolOperator(k2.toId()), project, "reservation kept");

        vm.prank(squatter);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(k2, 20_000);
        vm.prank(project);
        hook.scheduleBaseFee(k2, 1000);
    }

    /// Without a reservation (or after the admin drops it) the creator is the operator.
    function test_Gov_droppedReservationLeavesCreator() public {
        address creator2 = address(0xC2);
        PoolKey memory k2 = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.startPrank(admin);
        hook.setOperator(k2, address(0x9A0));
        hook.setOperator(k2, address(0));
        vm.stopPrank();
        vm.prank(creator2, creator2);
        manager.initialize(k2, SQRT_PRICE_1_1);
        assertEq(hook.getPoolOperator(k2.toId()), creator2);
    }

    function test_Gov_loweringAlsoWaits12Hours() public {
        _setBase(20_000);
        _schedule(creator, 100);
        _warp(12 hours - 1);
        vm.expectRevert(bytes("Delay not elapsed"));
        vm.prank(admin);
        hook.executeBaseFee(pk);
    }

    function test_Gov_operatorRange() public {
        vm.startPrank(creator);
        vm.expectRevert(bytes("Base fee out of range"));
        hook.scheduleBaseFee(pk, 99);
        vm.expectRevert(bytes("Base fee out of range"));
        hook.scheduleBaseFee(pk, 20_001);
        vm.expectRevert(bytes("Base fee out of range"));
        hook.scheduleBaseFee(pk, 0); // only the admin can return a pool to the default
        hook.scheduleBaseFee(pk, 100);
        hook.scheduleBaseFee(pk, 20_000);
        vm.stopPrank();
    }

    function test_Gov_strangerCannotSchedule() public {
        vm.prank(stranger);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 3000);
    }

    /// The operator is tx.origin at creation; a contract it calls through is not the operator.
    function test_Gov_operatorMustCallDirectly() public {
        vm.prank(address(this), creator); // tx.origin = creator, msg.sender = this contract
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 3000);
    }

    // ------------------------------------------------------------------ admin priority (B)

    function test_Gov_adminTakes6HoursAndOverridesOperator() public {
        _schedule(creator, 3000);
        _schedule(admin, 500);
        BVCCFeeGovernance.Pending memory p = hook.getPendingBaseFee(pid);
        assertEq(p.fee, 500);
        assertTrue(p.byAdmin);
        assertEq(p.effectiveAt, ts + 6 hours);

        vm.prank(creator);
        vm.expectRevert(bytes("Admin change pending"));
        hook.scheduleBaseFee(pk, 3000);

        _warp(6 hours);
        vm.prank(admin);
        hook.executeBaseFee(pk);
        assertEq(hook.getPoolBaseFee(pk), 500);

        _schedule(creator, 3000); // free again once the admin change is applied
    }

    function test_Gov_cancelRules() public {
        _schedule(creator, 3000);
        vm.prank(creator);
        hook.cancelBaseFee(pk);
        assertEq(hook.getPendingBaseFee(pid).effectiveAt, 0);

        _schedule(admin, 500);
        vm.prank(creator);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.cancelBaseFee(pk); // the operator cannot cancel the admin's change

        _schedule(admin, 500);
        vm.prank(admin);
        hook.cancelBaseFee(pk);

        _schedule(creator, 3000);
        vm.prank(admin);
        hook.cancelBaseFee(pk); // the admin cancels the operator's change

        vm.prank(stranger);
        vm.expectRevert(bytes("Nothing pending"));
        hook.cancelBaseFee(pk);
    }

    function test_Gov_adminReturnsPoolToDefault() public {
        _setBase(5000);
        _schedule(admin, 0);
        _warp(6 hours);
        vm.prank(admin);
        hook.executeBaseFee(pk);
        assertEq(hook.getPoolBaseFee(pk), 2500);
    }

    function test_Gov_adminRoleCheckedLive() public {
        vm.startPrank(admin);
        hook.revokeRole(hook.FEE_MANAGER_ROLE(), admin);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 500);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ operator assignment (C)

    function test_Gov_adminReplacesOperatorBaseFeeStays() public {
        _schedule(creator, 3000);
        _warp(12 hours);
        vm.prank(admin);
        hook.executeBaseFee(pk);
        _schedule(creator, 4000); // pending when the operator is replaced

        vm.prank(admin);
        hook.setOperator(pk, newOp);
        assertEq(hook.getPoolOperator(pid), newOp);
        assertEq(hook.getPoolBaseFee(pk), 3000, "base fee stays");
        assertEq(hook.getPendingBaseFee(pid).effectiveAt, 0, "old operator's change dropped");

        vm.prank(creator);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 5000);
        _schedule(newOp, 5000);
    }

    function test_Gov_adminRemovesOperator() public {
        vm.prank(admin);
        hook.setOperator(pk, address(0));
        assertEq(hook.getPoolOperator(pid), address(0));
        vm.prank(creator);
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 5000);
        vm.prank(address(0));
        vm.expectRevert(bytes("Only admin or operator"));
        hook.scheduleBaseFee(pk, 5000);
        _setBase(5000); // the admin still can
    }

    function test_Gov_setOperatorOnlyAdmin() public {
        vm.prank(creator);
        vm.expectRevert(bytes("Only admin"));
        hook.setOperator(pk, creator);
    }

    function test_Gov_twoStepHandOver() public {
        vm.prank(stranger);
        vm.expectRevert(bytes("Only operator"));
        hook.transferOperator(pk, stranger);

        vm.prank(creator);
        hook.transferOperator(pk, newOp);
        assertEq(hook.getPoolOperator(pid), creator, "not until accepted");

        vm.prank(stranger);
        vm.expectRevert(bytes("Only pending operator"));
        hook.acceptOperator(pk);

        vm.prank(newOp);
        hook.acceptOperator(pk);
        assertEq(hook.getPoolOperator(pid), newOp);

        vm.prank(newOp);
        vm.expectRevert(bytes("Only pending operator"));
        hook.acceptOperator(pk); // single use
    }

    function test_Gov_handOverCanBeCancelledOrDroppedByAdmin() public {
        vm.prank(creator);
        hook.transferOperator(pk, newOp);
        vm.prank(creator);
        hook.transferOperator(pk, address(0)); // cancel
        vm.prank(newOp);
        vm.expectRevert(bytes("Only pending operator"));
        hook.acceptOperator(pk);

        vm.prank(creator);
        hook.transferOperator(pk, newOp);
        vm.prank(admin);
        hook.setOperator(pk, creator); // admin action drops the pending hand-over
        vm.prank(newOp);
        vm.expectRevert(bytes("Only pending operator"));
        hook.acceptOperator(pk);
    }

    // ------------------------------------------------------------------ default base fee

    function test_Gov_defaultBaseFee() public {
        vm.prank(creator);
        vm.expectRevert(bytes("Only admin"));
        hook.scheduleDefaultBaseFee(500);

        vm.prank(admin);
        hook.scheduleDefaultBaseFee(500);
        _warp(6 hours - 1);
        vm.expectRevert(bytes("Delay not elapsed"));
        vm.prank(admin);
        hook.executeDefaultBaseFee();
        _warp(1);
        vm.prank(admin);
        hook.executeDefaultBaseFee();
        assertEq(hook.getPoolBaseFee(pk), 500, "pools on the default follow it");

        _setBase(3000);
        vm.prank(admin);
        hook.scheduleDefaultBaseFee(700);
        _warp(6 hours);
        vm.prank(admin);
        hook.executeDefaultBaseFee();
        assertEq(hook.getPoolBaseFee(pk), 3000, "own base fee unaffected");

        vm.prank(admin);
        hook.scheduleDefaultBaseFee(900);
        vm.prank(admin);
        hook.cancelDefaultBaseFee();
        vm.expectRevert(bytes("Nothing pending"));
        vm.prank(admin);
        hook.executeDefaultBaseFee();
    }

    function test_Gov_baseFeeTakesEffectOnSwaps() public {
        _setBase(10_000);
        (uint24 f,,,,, uint24 rev) = hook.quoteSwapFee(pk, address(0xFEE5), true);
        f -= rev;
        assertGe(f, 8000, "dynamic around the new base");
        assertLe(f, 30_000);
    }

    // ------------------------------------------------------------------ single gas rule

    function test_GasRule_capAtBasePlus2PercentWithVolatility() public {
        _setBase(10_000); // 1 %
        _makeVolatile();
        assertEq(_f(1 gwei), 30_000, "x4 volatility would be 4 %, capped at 1 % + 2 %");
        assertEq(_f(6 gwei), 30_000, "high gas: same cap");
        assertEq(_f(25 gwei), 30_000, "extreme gas: same cap");
    }

    function test_GasRule_lowBaseNotReachedByCap() public {
        _setBase(250);
        _makeVolatile();
        assertEq(_f(1 gwei), 1000, "x4 volatility, far below the cap");
        assertEq(_f(6 gwei), 1400, "x5.6 at high gas");
        assertEq(_f(15 gwei), 1625, "x6.5 at very high gas");
        assertEq(_f(25 gwei), 1875, "x7.5 at extreme gas");
    }

    /// A high base fee never drops at high gas: more gas never charges less.
    function test_GasRule_highBaseKeepsFeeAtHighGas() public {
        _setBase(20_000);
        uint24 normal = _f(1 gwei);
        uint24 high = _f(6 gwei);
        assertEq(high, 40_000, "2 % + 2 %");
        assertGe(high, normal);
    }

    /// For any base and either market state, F never decreases as gas rises and never exceeds
    /// base + 2 %.
    function testFuzz_GasRule_monotonicAndCapped(uint24 base, bool volatileMarket) public {
        base = uint24(bound(base, 100, 20_000));
        _setBase(base);
        if (volatileMarket) _makeVolatile();
        uint24 f0 = _f(1 gwei);
        uint24 f1 = _f(6 gwei);
        uint24 f2 = _f(15 gwei);
        uint24 f3 = _f(25 gwei);
        assertLe(f0, f1);
        assertLe(f1, f2);
        assertLe(f2, f3);
        assertLe(f3, uint256(base) + 20_000);
    }

    /// Pausing the gas surcharge must not let a swapper dodge the dynamic fee by
    /// paying 1 wei more gas. With the pause, high gas charges what normal gas charges.
    function test_GasRule_pausedGasSurchargeStillChargesDynamic() public {
        _setBase(1000);
        _makeVolatile();
        vm.prank(admin);
        hook.pauseEmergencyFees(pk);
        uint24 normal = _f(1 gwei);
        assertEq(normal, 4000, "x4 volatility");
        assertEq(_f(5 gwei + 1), normal);
        assertEq(_f(25 gwei), normal);
    }

    /// A chain with no gas settings (e.g. the chain id changed after a fork) never charges 0.
    function test_GasRule_unconfiguredChainChargesNormalFee() public {
        _setBase(1000);
        uint24 normal = _f(1 gwei);
        vm.chainId(999_999);
        assertEq(_f(100 gwei), normal);
        assertGt(normal, 0);
    }

    /// A pool nobody configured charges 0.25 %: LPs keep 0.225 %, the hook adds 0.05 %.
    function test_Gov_defaultBaseFeeCostOfASwap() public {
        (uint24 f, uint24 lp, uint256 hookPpm, uint256 total,,) = hook.quoteSwapFee(pk, address(0xFEE5), true);
        assertEq(f, 2500);
        assertEq(lp, 2250);
        assertEq(hookPpm, 500);
        assertEq(total, 2750);
    }

    // ------------------------------------------------------------------ expiry

    function test_Gov_scheduledChangeExpiresAfter7Days() public {
        _schedule(creator, 3000);
        _warp(12 hours + 7 days);
        uint256 snap = vm.snapshotState();
        vm.prank(admin);
        hook.executeBaseFee(pk); // last second of the window
        vm.revertToState(snap);
        _warp(1);
        vm.expectRevert(bytes("Change expired"));
        vm.prank(admin);
        hook.executeBaseFee(pk);
        assertEq(hook.getPoolBaseFee(pk), 2500);
        _schedule(creator, 3000); // can be scheduled again
    }

    function test_Gov_expiredAdminChangeNoLongerBlocksOperator() public {
        _schedule(admin, 500);
        _warp(6 hours + 7 days + 1);
        vm.expectRevert(bytes("Change expired"));
        vm.prank(admin);
        hook.executeBaseFee(pk);
        _schedule(creator, 3000);
        assertFalse(hook.getPendingBaseFee(pid).byAdmin);
    }

    function test_Gov_defaultChangeExpires() public {
        vm.prank(admin);
        hook.scheduleDefaultBaseFee(500);
        _warp(6 hours + 7 days + 1);
        vm.expectRevert(bytes("Change expired"));
        vm.prank(admin);
        hook.executeDefaultBaseFee();
    }

    function test_GasRule_quoteMatchesChargedAtHighGas() public {
        _setBase(10_000);
        _makeVolatile();
        vm.txGasPrice(6 gwei);
        address trader = address(0x7AD3);
        (, uint24 lp,,,,) = hook.quoteSwapFee(pk, trader, true);
        vm.recordLogs();
        vm.prank(address(this), trader); // tx.origin = trader, tokens from this contract
        swap(pk, true, -int256(0.1 ether), ZERO_BYTES);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 coreSwap = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == coreSwap) {
                (,,,,, uint24 fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                assertEq(fee, lp);
                seen = true;
            }
        }
        assertTrue(seen);
        assertEq(lp, 27_000, "0.9 x 3 %");
    }

    function test_GasRule_gasMultiplierFloor() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes("Min x5.6"));
        hook.setEmergencyMultipliers(55_999, 65_000, 75_000);
        vm.expectRevert(bytes("Must be increasing"));
        hook.setEmergencyMultipliers(56_000, 56_000, 75_000);
        hook.setEmergencyMultipliers(56_000, 60_000, 70_000);
        vm.stopPrank();
    }

}
