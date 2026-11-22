// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {EasyPosm} from "../utils/libraries/EasyPosm.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

/// @notice v5 liquidity rules: minimum range width (400 ticks by default, admin 100-2,000) and
///         anti-JIT window (30 min per position). Fees are always paid out; those paid inside
///         the window become the position's debt. A removal inside the window pays a penalty of
///         (fees + debt) x time left / window from its principal, donated to the LPs in range.
///         Liquidity goes through the unchecked test router because an add may now pay fees.
contract BVCCAntiJITTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant DONATED_TOPIC = keccak256("LiquidityPenaltyDonated(bytes32,bytes32,uint256,uint256)");
    uint256 internal constant WINDOW = 30 minutes;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    PoolKey internal pk;
    PoolId internal pid;
    uint256 internal bn = 100;
    uint256 internal ts = 1_000_000;

    bytes32 internal constant HONEST = bytes32(0);
    bytes32 internal constant BOT = bytes32(uint256(1));
    int24 internal constant BOT_LOWER = -240;
    int24 internal constant BOT_UPPER = 240;
    int128 internal constant BOT_LIQ = 10_000 ether;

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

        (pk, pid) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        _modify(pk, HONEST, -6000, 6000, 1000 ether);
        // The honest LP is past its own window before any test starts.
        _advance(10, WINDOW + 1);
    }

    // ------------------------------------------------------------------ helpers

    function _advance(uint256 blocks, uint256 secs) internal {
        bn += blocks;
        ts += secs;
        vm.roll(bn);
        vm.warp(ts);
    }

    function _modify(PoolKey memory key, bytes32 salt, int24 lower, int24 upper, int256 liq)
        internal
        returns (BalanceDelta)
    {
        return modifyLiquidityNoChecks.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: liq, salt: salt}), ZERO_BYTES
        );
    }

    function _botAdd() internal returns (BalanceDelta) {
        return _modify(pk, BOT, BOT_LOWER, BOT_UPPER, BOT_LIQ);
    }

    function _botRemove() internal returns (BalanceDelta) {
        return _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ);
    }

    function _honestRemove() internal returns (BalanceDelta) {
        return _modify(pk, HONEST, -6000, 6000, -1000 ether);
    }

    function _swap0(uint256 amountIn) internal {
        swap(pk, true, -int256(amountIn), ZERO_BYTES);
    }

    /// @dev Claims the hook holds beyond its own swap fees (swap fees are claims too).
    function _claims(Currency c) internal view returns (uint256) {
        return manager.balanceOf(address(hook), c.toId()) - hook.accruedInputClaimFees(Currency.unwrap(c));
    }

    /// Sum of LiquidityPenaltyDonated amounts in the recorded logs.
    function _donated(Vm.Log[] memory logs) internal pure returns (uint256 a0, uint256 a1, uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == DONATED_TOPIC) {
                (uint256 x0, uint256 x1) = abi.decode(logs[i].data, (uint256, uint256));
                a0 += x0;
                a1 += x1;
                n++;
            }
        }
    }

    /// Bot round trip (add, swap, wait `elapsed`, remove). Returns what the remove paid out.
    function _botRoundTrip(uint256 swapIn, uint256 elapsed) internal returns (BalanceDelta out) {
        _botAdd();
        _swap0(swapIn);
        if (elapsed > 0) _advance(1, elapsed);
        out = _botRemove();
    }

    /// Fees the bot earns in a round trip, measured against a removal after the window.
    function _botFees(uint256 swapIn) internal returns (uint256 fees0) {
        uint256 snap = vm.snapshotState();
        BalanceDelta late = _botRoundTrip(swapIn, WINDOW);
        vm.revertToState(snap);
        snap = vm.snapshotState();
        BalanceDelta early = _botRoundTrip(swapIn, 0);
        vm.revertToState(snap);
        fees0 = uint256(int256(late.amount0() - early.amount0()));
    }

    // ------------------------------------------------------------------ width

    function test_AntiJIT_defaultWidthIs400RoundedUpToSpacing() public {
        assertEq(hook.minRangeWidthTicks(), 400);
        // Spacing 60: 400 rounds up to 420.
        vm.expectRevert();
        _modify(pk, BOT, -180, 180, 1 ether); // 360
        _modify(pk, BOT, -240, 180, 1 ether); // 420 ok
    }

    function test_AntiJIT_narrowRevertMessage() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                bytes4(keccak256("WrappedError(address,bytes4,bytes,bytes)")),
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSignature("Error(string)", "Range too narrow"),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        _modify(pk, BOT, -120, 120, 1 ether);
    }

    function test_AntiJIT_spacingOneExactBoundary() public {
        (PoolKey memory k,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 1, SQRT_PRICE_1_1);
        vm.expectRevert();
        _modify(k, HONEST, -200, 199, 1 ether); // 399
        _modify(k, HONEST, -200, 200, 1 ether); // 400
    }

    function test_AntiJIT_fullRangeAndWideSpacingAlwaysAllowed() public {
        _modify(pk, BOT, TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 1 ether);
        (PoolKey memory k,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 500, SQRT_PRICE_1_1);
        _modify(k, HONEST, -500, 0, 1 ether); // one spacing of 500 >= 400
    }

    function test_AntiJIT_removeIsNeverBlockedByWidth() public {
        _modify(pk, BOT, -240, 240, 1 ether);
        vm.prank(admin);
        hook.setMinRangeWidth(2_000);
        _advance(1, WINDOW);
        _modify(pk, BOT, -240, 240, -1 ether); // remove of an old, now narrow position still works
    }

    function test_AntiJIT_setMinRangeWidthBoundsAndRole() public {
        vm.expectRevert();
        hook.setMinRangeWidth(500);

        vm.startPrank(admin);
        vm.expectRevert(bytes("Width out of range"));
        hook.setMinRangeWidth(99);
        vm.expectRevert(bytes("Width out of range"));
        hook.setMinRangeWidth(2_001);
        hook.setMinRangeWidth(100);
        assertEq(hook.minRangeWidthTicks(), 100);
        hook.setMinRangeWidth(1_000);
        vm.stopPrank();

        vm.expectRevert();
        _modify(pk, BOT, -480, 480, 1 ether); // 960 < 1,020
        _modify(pk, BOT, -540, 480, 1 ether); // 1,020
    }

    // ------------------------------------------------------------------ anti-JIT core

    /// JIT: add, swap, remove in the same block. The bot keeps none of the fees and the honest LP
    /// gets them through the donation.
    function test_AntiJIT_sameBlockJitLosesAllFeesToHonestLp() public {
        uint256 fees = _botFees(10 ether);
        assertGt(fees, 0, "bot earns fees when it waits");

        uint256 snap = vm.snapshotState();
        _botRoundTrip(10 ether, WINDOW);
        _advance(1, 1);
        BalanceDelta honestWithoutPenalty = _honestRemove();
        vm.revertToState(snap);

        vm.recordLogs();
        _botRoundTrip(10 ether, 0);
        (uint256 d0, uint256 d1, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 1);
        assertEq(d0, fees, "100 % of the fees donated");
        assertEq(d1, 0);
        _advance(1, 1);
        BalanceDelta honestWithPenalty = _honestRemove();
        assertApproxEqAbs(honestWithPenalty.amount0() - honestWithoutPenalty.amount0(), int128(int256(fees)), 2);
        assertEq(_claims(currency0), 0);
        assertEq(_claims(currency1), 0);
    }

    function test_AntiJIT_penaltyFallsLinearly() public {
        uint256 fees = _botFees(10 ether);
        uint256[4] memory waits = [uint256(1), 450, 900, 1799];
        for (uint256 i; i < waits.length; i++) {
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            _botRoundTrip(10 ether, waits[i]);
            (uint256 d0,,) = _donated(vm.getRecordedLogs());
            assertEq(d0, fees * (WINDOW - waits[i]) / WINDOW, "linear penalty");
            vm.revertToState(snap);
        }
        // At the end of the window: no penalty.
        vm.recordLogs();
        _botRoundTrip(10 ether, WINDOW);
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0);
    }

    /// Point 2 of the review: adding 1 wei inside the window pays the fees but records them as
    /// debt, so leaving inside the window gives them back from the principal.
    function test_AntiJIT_tinyAddPaysFeesButEarlyExitRepaysThem() public {
        uint256 snap = vm.snapshotState();
        BalanceDelta early = _botRoundTrip(10 ether, 0); // no fees kept
        vm.revertToState(snap);
        uint256 fees = _botFees(10 ether);

        _botAdd();
        _swap0(10 ether);
        BalanceDelta tiny = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1);
        assertApproxEqAbs(uint256(int256(tiny.amount0())), fees, 1, "fees paid on the tiny add");
        vm.recordLogs();
        BalanceDelta out = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ - 1);
        (uint256 d0,,) = _donated(vm.getRecordedLogs());
        assertApproxEqAbs(d0, fees, 1, "debt donated");
        assertApproxEqAbs(int256(tiny.amount0()) + out.amount0(), int256(early.amount0()), 2, "bot keeps nothing");
        assertEq(_claims(currency0), 0, "hook holds nothing");
    }

    function test_AntiJIT_tinyAddAfterWindowPaysFeesNormally() public {
        _botAdd();
        _swap0(10 ether);
        _advance(1, WINDOW);
        BalanceDelta tiny = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1);
        assertGt(tiny.amount0(), 0, "fees paid out after the window");
        _advance(1, WINDOW);
        vm.recordLogs();
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ - 1);
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0, "fees collected after the window are not debt");
    }

    function test_AntiJIT_debtDroppedAfterWindow() public {
        uint256 snap = vm.snapshotState();
        BalanceDelta ref = _botRoundTrip(10 ether, WINDOW);
        vm.revertToState(snap);

        _botAdd();
        _swap0(10 ether);
        BalanceDelta tiny = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1); // debt = fees
        _advance(1, WINDOW);
        vm.recordLogs();
        BalanceDelta out = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ - 1);
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0, "no penalty after the window");
        assertApproxEqAbs(int256(tiny.amount0()) + out.amount0(), int256(ref.amount0()), 2);
    }

    /// Collect (zero-liquidity remove) inside the window pays the fees (PositionManager-safe).
    /// Leaving inside the window takes them back from the principal.
    function test_AntiJIT_collectInWindowPaysThenEarlyExitRepays() public {
        uint256 snap = vm.snapshotState();
        BalanceDelta early = _botRoundTrip(10 ether, 0);
        vm.revertToState(snap);
        uint256 fees = _botFees(10 ether);

        _botAdd();
        _swap0(10 ether);
        vm.recordLogs();
        BalanceDelta collect = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0);
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0, "no penalty on collect");
        assertEq(uint256(int256(collect.amount0())), fees, "collect pays the fees");

        vm.recordLogs();
        BalanceDelta out = _botRemove();
        (uint256 d0,,) = _donated(vm.getRecordedLogs());
        assertEq(d0, fees, "debt donated from principal");
        assertEq(int256(collect.amount0()) + out.amount0(), int256(early.amount0()), "bot keeps nothing");
    }

    function test_AntiJIT_collectInWindowThenExitAfterWindowKeepsFees() public {
        uint256 snap = vm.snapshotState();
        BalanceDelta ref = _botRoundTrip(10 ether, WINDOW);
        vm.revertToState(snap);

        _botAdd();
        _swap0(10 ether);
        BalanceDelta collect = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0);
        _advance(1, WINDOW);
        vm.recordLogs();
        BalanceDelta out = _botRemove();
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0);
        assertEq(int256(collect.amount0()) + out.amount0(), int256(ref.amount0()));
    }

    /// A removal too small to cover the penalty is refused with a clear message.
    function test_AntiJIT_smallEarlyExitRevertsWithMessage() public {
        _botAdd();
        _swap0(10 ether);
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0); // debt = fees
        vm.expectRevert(
            abi.encodeWithSelector(
                bytes4(keccak256("WrappedError(address,bytes4,bytes,bytes)")),
                address(hook),
                IHooks.afterRemoveLiquidity.selector,
                abi.encodeWithSignature("Error(string)", "Early exit penalty exceeds withdrawal"),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -0.001 ether);
        _botRemove(); // a full exit covers it
    }

    /// Point 1: the timer is per position and restarts on every add.
    function test_AntiJIT_timerRestartsOnAdd() public {
        _botAdd();
        _advance(1, WINDOW - 60);
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1); // restart
        _advance(1, 120); // 31 min after the first add, 2 min after the last
        _swap0(10 ether);
        vm.recordLogs();
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ - 1);
        (uint256 d0,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 1);
        assertGt(d0, 0);
    }

    function test_AntiJIT_timerIsPerPosition() public {
        // A fresh add by another position does not touch the honest LP's timer.
        _botAdd();
        _swap0(10 ether);
        vm.recordLogs();
        _modify(pk, HONEST, -6000, 6000, -500 ether);
        (,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 0, "honest LP not penalized");
    }

    function test_AntiJIT_noLpsInRangeBlocksRemovalUntilWindowEnds() public {
        (PoolKey memory k,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 120, SQRT_PRICE_1_1);
        _modify(k, BOT, BOT_LOWER, BOT_UPPER, BOT_LIQ);
        swap(k, true, -int256(1 ether), ZERO_BYTES);
        vm.expectRevert();
        _modify(k, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ);
        _advance(1, WINDOW);
        _modify(k, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ);
    }

    function test_AntiJIT_noFeesNoPenaltyNoRevert() public {
        (PoolKey memory k,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 240, SQRT_PRICE_1_1);
        _modify(k, BOT, BOT_LOWER, BOT_UPPER, BOT_LIQ);
        _modify(k, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ); // sole LP, no swaps: exits freely
    }

    function test_AntiJIT_activeInEmergencyMode() public {
        uint256 fees = _botFees(10 ether);
        vm.prank(admin);
        hook.activateEmergencyMode(pk);
        uint256 feesEmergency = _botFees(10 ether);
        assertGt(fees, 0);
        vm.recordLogs();
        _botRoundTrip(10 ether, 0);
        (uint256 d0,,) = _donated(vm.getRecordedLogs());
        assertEq(d0, feesEmergency);
    }

    function test_AntiJIT_nativeEthPool() public {
        vm.deal(address(this), 100_000 ether);
        (PoolKey memory k,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1
        );
        modifyLiquidityNoChecks.modifyLiquidity{value: 10_000 ether}(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: HONEST}), ZERO_BYTES
        );
        _advance(1, WINDOW);
        modifyLiquidityNoChecks.modifyLiquidity{value: 10_000 ether}(
            k, ModifyLiquidityParams({tickLower: BOT_LOWER, tickUpper: BOT_UPPER, liquidityDelta: BOT_LIQ, salt: BOT}), ZERO_BYTES
        );
        swapNativeInput(k, true, -int256(1 ether), ZERO_BYTES, 1 ether);
        BalanceDelta collect = modifyLiquidityNoChecks.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: BOT_LOWER, tickUpper: BOT_UPPER, liquidityDelta: 0, salt: BOT}), ZERO_BYTES
        );
        assertGt(collect.amount0(), 0, "native fees paid on collect");
        vm.recordLogs();
        modifyLiquidityNoChecks.modifyLiquidity(
            k,
            ModifyLiquidityParams({tickLower: BOT_LOWER, tickUpper: BOT_UPPER, liquidityDelta: -BOT_LIQ, salt: BOT}),
            ZERO_BYTES
        );
        (uint256 d0,, uint256 n) = _donated(vm.getRecordedLogs());
        assertEq(n, 1);
        assertEq(d0, uint256(int256(collect.amount0())), "native debt donated");
        assertEq(_claims(CurrencyLibrary.ADDRESS_ZERO), 0);
    }

    // ------------------------------------------------------------------ access

    function test_AntiJIT_callbacksOnlyFromPoolManager() public {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: BOT_LOWER, tickUpper: BOT_UPPER, liquidityDelta: 1, salt: BOT});
        vm.expectRevert();
        hook.beforeAddLiquidity(address(this), pk, p, ZERO_BYTES);
        vm.expectRevert();
        hook.afterAddLiquidity(address(this), pk, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), ZERO_BYTES);
        vm.expectRevert();
        hook.afterRemoveLiquidity(address(this), pk, p, BalanceDelta.wrap(0), BalanceDelta.wrap(0), ZERO_BYTES);
    }

    // ------------------------------------------------------------------ window view

    function _window(bytes32 salt, int24 lower, int24 upper) internal view returns (uint256 e, uint256 d0, uint256 d1) {
        return hook.getLiquidityWindow(pid, address(modifyLiquidityNoChecks), lower, upper, salt);
    }

    function test_AntiJIT_windowView_neverAdded() public view {
        (uint256 e, uint256 d0, uint256 d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(e + d0 + d1, 0);
        (e,,) = hook.getLiquidityWindow(pid, address(0xBEEF), -6000, 6000, HONEST);
        assertEq(e, 0, "other owner, same range and salt");
    }

    function test_AntiJIT_windowView_tracksAddDebtAndEnd() public {
        _botAdd();
        uint256 addedAt = ts;
        (uint256 e, uint256 d0, uint256 d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(e, addedAt + WINDOW);
        assertEq(d0 + d1, 0, "no debt before any collect");

        _swap0(10 ether);
        _advance(1, 60);
        BalanceDelta collect = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0);
        (e, d0, d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(e, addedAt + WINDOW, "collect does not restart the window");
        assertEq(d0, uint256(int256(collect.amount0())), "collected fees are debt");
        assertEq(d1, uint256(int256(collect.amount1())));

        _advance(1, WINDOW - 61);
        (, d0,) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertGt(d0, 0, "last second of the window");
        _advance(1, 1);
        (e, d0, d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(e, addedAt + WINDOW);
        assertEq(d0 + d1, 0, "debt dropped once the window ends");

        _advance(1, 100);
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1);
        (e,,) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(e, ts + WINDOW, "add restarts the window");
    }

    /// With all fees collected, the view gives the exact penalty of an early exit.
    function test_AntiJIT_windowView_predictsPenalty() public {
        _botAdd();
        _swap0(10 ether);
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0);
        _advance(1, 10 minutes);
        (uint256 e, uint256 d0, uint256 d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        uint256 left = e - ts;
        vm.recordLogs();
        _botRemove();
        (uint256 p0, uint256 p1,) = _donated(vm.getRecordedLogs());
        assertEq(p0, d0 * left / WINDOW);
        assertEq(p1, d1 * left / WINDOW);
        (, d0, d1) = _window(BOT, BOT_LOWER, BOT_UPPER);
        assertEq(d0 + d1, 0, "removal clears the debt");
    }

    function test_AntiJIT_permissions() public view {
        Hooks.Permissions memory perm = hook.getHookPermissions();
        assertTrue(perm.beforeAddLiquidity);
        assertTrue(perm.afterAddLiquidity);
        assertTrue(perm.afterRemoveLiquidity);
        assertTrue(perm.afterAddLiquidityReturnDelta);
        assertTrue(perm.afterRemoveLiquidityReturnDelta);
        assertFalse(perm.beforeRemoveLiquidity);
    }

    // ------------------------------------------------------------------ fuzz

    /// Whatever the bot does inside the window (nothing, a tiny add, or a collect), its total
    /// payout plus the donation equals the payout after the window, the donation follows the
    /// linear rule, and the hook holds no claims.
    function testFuzz_AntiJIT_conservationAndLinearPenalty(uint256 swapIn, uint256 elapsed, uint8 mode) public {
        swapIn = bound(swapIn, 0.01 ether, 20 ether);
        elapsed = bound(elapsed, 0, 2 * WINDOW);
        mode = uint8(bound(mode, 0, 2)); // 0 none, 1 tiny add, 2 collect

        uint256 snap = vm.snapshotState();
        BalanceDelta late = _botRoundTrip(swapIn, 2 * WINDOW);
        vm.revertToState(snap);
        snap = vm.snapshotState();
        BalanceDelta early = _botRoundTrip(swapIn, 0);
        vm.revertToState(snap);
        uint256 fees = uint256(int256(late.amount0() - early.amount0()));

        _botAdd();
        _swap0(swapIn);
        int256 mid;
        if (mode == 1) mid = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 1).amount0();
        if (mode == 2) mid = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, 0).amount0();
        if (elapsed > 0) _advance(1, elapsed);
        vm.recordLogs();
        BalanceDelta out = _modify(pk, BOT, BOT_LOWER, BOT_UPPER, mode == 1 ? -BOT_LIQ - 1 : -BOT_LIQ);
        (uint256 d0, uint256 d1,) = _donated(vm.getRecordedLogs());

        assertEq(d1, 0);
        assertEq(_claims(currency0), 0, "no claims");
        assertEq(_claims(currency1), 0);
        int256 total = mid + out.amount0();
        uint256 expected = elapsed >= WINDOW ? 0 : fees * (WINDOW - elapsed) / WINDOW;
        if (mode != 1) {
            assertEq(total + int256(d0), int256(late.amount0()), "payout + donation = payout after window");
            assertEq(d0, expected, "linear");
        } else {
            // The tiny add changes the principal by a few wei.
            assertApproxEqAbs(total + int256(d0), int256(late.amount0()), 2);
            assertApproxEqAbs(d0, expected, 1, "linear");
        }
    }

    // ------------------------------------------------------------------ gas

    function test_AntiJIT_gasReport() public {
        uint256 g = gasleft();
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, BOT_LIQ);
        emit log_named_uint("add (new position)", g - gasleft());
        _swap0(1 ether);
        _advance(1, WINDOW);
        g = gasleft();
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ / 2);
        emit log_named_uint("remove after window", g - gasleft());
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, BOT_LIQ / 2);
        _swap0(1 ether);
        g = gasleft();
        _modify(pk, BOT, BOT_LOWER, BOT_UPPER, -BOT_LIQ);
        emit log_named_uint("remove inside window (donation)", g - gasleft());
    }
}

/// The same rules through Uniswap's PositionManager (owner = PositionManager, salt = tokenId),
/// the path normal LPs use. Its slippage checks look at principal = payout - fees, so collects
/// and adds must not be touched by the hook; only removals carry the penalty.
contract BVCCAntiJITPositionManagerTest is BaseTest {
    using EasyPosm for *;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 internal constant DONATED_TOPIC = keccak256("LiquidityPenaltyDonated(bytes32,bytes32,uint256,uint256)");
    uint256 internal constant WINDOW = 30 minutes;

    BVCCDynamicFeeHook internal hook;
    PoolKey internal key;
    Currency internal c0;
    Currency internal c1;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);
        vm.txGasPrice(1 gwei);
        deployArtifactsAndLabel();
        (c0, c1) = deployCurrencyPair();
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(poolManager, address(0xA11CE)), address(flags));
        hook = BVCCDynamicFeeHook(payable(address(flags)));
        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        _mint(-6000, 6000, 1000 ether); // LPs already in the pool
        vm.warp(block.timestamp + WINDOW + 1);
        vm.roll(block.number + 10);
    }

    // ------------------------------------------------------------------ helpers

    function _mint(int24 lower, int24 upper, uint256 liq) internal returns (uint256 id) {
        (id,) = positionManager.mint(
            key, lower, upper, liq, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    function _decrease(uint256 id, uint256 liq, uint256 min0, uint256 min1) public {
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(id, liq, min0, min1, bytes(""));
        params[1] = abi.encode(c0, c1, address(this));
        positionManager.modifyLiquidities(
            abi.encode(abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR)), params),
            block.timestamp
        );
    }

    function _increase(uint256 id, uint256 liq, uint256 max0, uint256 max1) public {
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(id, liq, max0, max1, bytes(""));
        params[1] = abi.encode(c0);
        params[2] = abi.encode(c1);
        positionManager.modifyLiquidities(
            abi.encode(
                abi.encodePacked(
                    uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.CLOSE_CURRENCY), uint8(Actions.CLOSE_CURRENCY)
                ),
                params
            ),
            block.timestamp
        );
    }

    function _collect(uint256 id) internal returns (uint256 got0, uint256 got1) {
        uint256 b0 = c0.balanceOfSelf();
        uint256 b1 = c1.balanceOfSelf();
        _decrease(id, 0, 0, 0);
        got0 = c0.balanceOfSelf() - b0;
        got1 = c1.balanceOfSelf() - b1;
    }

    function _exit(uint256 id, uint256 liq, uint256 min0, uint256 min1) internal returns (uint256 got0, uint256 got1) {
        uint256 b0 = c0.balanceOfSelf();
        uint256 b1 = c1.balanceOfSelf();
        _decrease(id, liq, min0, min1);
        got0 = c0.balanceOfSelf() - b0;
        got1 = c1.balanceOfSelf() - b1;
    }

    function _swap(uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", address(this), block.timestamp);
    }

    function _donations(Vm.Log[] memory logs) internal pure returns (uint256 a0, uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == DONATED_TOPIC) {
                (uint256 x0,) = abi.decode(logs[i].data, (uint256, uint256));
                a0 += x0;
                n++;
            }
        }
    }

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i <= hay.length - needle.length; i++) {
            bool ok = true;
            for (uint256 j; j < needle.length; j++) {
                if (hay[i + j] != needle[j]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    // ------------------------------------------------------------------ tests

    /// 1. Collect inside the window does not revert and pays the fees.
    function test_AntiJIT_posm_1_collectInWindowWorks() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        _swap(10 ether, true);
        (uint256 got0,) = _collect(id);
        assertGt(got0, 0, "fees paid");
    }

    /// 2. Bot: add, swap, collect, leave inside the window: it ends with no fees.
    function test_AntiJIT_posm_2_botCollectThenExitKeepsNothing() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        _swap(10 ether, true);
        // The swap moved the bot's principal (more token0, less token1); measure it after the
        // window to separate principal from fees.
        uint256 snap = vm.snapshotState();
        vm.warp(block.timestamp + WINDOW);
        (uint256 late0, uint256 late1) = _exit(id, 10_000 ether, 0, 0);
        vm.revertToState(snap);

        (uint256 fees0,) = _collect(id);
        assertGt(fees0, 0);
        vm.recordLogs();
        (uint256 out0, uint256 out1) = _exit(id, 10_000 ether, 0, 0);
        (uint256 d0, uint256 n) = _donations(vm.getRecordedLogs());
        assertEq(n, 1);
        assertEq(d0, fees0, "collected fees donated from principal");
        assertEq(fees0 + out0 + d0, late0, "payout + donation = payout after window");
        assertEq(out1, late1);
        assertEq(fees0 + out0, late0 - fees0, "bot keeps no fees");
    }

    /// 3. Normal LP from the web with 0.5 % slippage: small collect, then exit inside the
    ///    window. Works: the penalty is far below 0.5 % of the principal.
    function test_AntiJIT_posm_3_normalLpWithHalfPercentSlippage() public {
        uint256 id = _mint(-600, 600, 100 ether);
        _swap(1 ether, true);
        _swap(1 ether, false);
        vm.warp(block.timestamp + 10 minutes);
        _collect(id);

        // Principal the web would quote (measured after the window, when there is no penalty).
        uint256 snap = vm.snapshotState();
        vm.warp(block.timestamp + WINDOW);
        (uint256 p0, uint256 p1) = _exit(id, 100 ether, 0, 0);
        vm.revertToState(snap);

        vm.warp(block.timestamp + 10 minutes); // 20 min after the add
        vm.recordLogs();
        (uint256 got0, uint256 got1) = _exit(id, 100 ether, p0 * 995 / 1000, p1 * 995 / 1000);
        (uint256 d0, uint256 n) = _donations(vm.getRecordedLogs());
        assertEq(n, 1, "penalty paid");
        assertGt(d0, 0);
        assertGe(got0, p0 * 995 / 1000);
        assertGe(got1, p1 * 995 / 1000);
        emit log_named_uint("penalty token0 (bps of principal x100)", d0 * 1_000_000 / p0);
    }

    /// 4. Collect inside the window, exit after it: no discount.
    function test_AntiJIT_posm_4_collectInWindowExitAfterNoDiscount() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        _swap(10 ether, true);
        (uint256 fees0,) = _collect(id);
        uint256 snap = vm.snapshotState();
        vm.warp(block.timestamp + WINDOW);
        (uint256 ref0, uint256 ref1) = _exit(id, 10_000 ether, 0, 0);
        vm.revertToState(snap);
        vm.warp(block.timestamp + WINDOW);
        vm.recordLogs();
        (uint256 out0, uint256 out1) = _exit(id, 10_000 ether, 0, 0);
        (, uint256 n) = _donations(vm.getRecordedLogs());
        assertEq(n, 0);
        assertEq(out0, ref0);
        assertEq(out1, ref1);
        assertGt(fees0, 0);
    }

    /// 5. Out-of-range position with debt inside the window: clear error, exit after the window.
    function test_AntiJIT_posm_5_outOfRangeWithDebtClearError() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        _swap(10 ether, true); // fees in token0
        _collect(id); // debt in token0
        _swap(400 ether, false); // price above the range: the position holds only token1
        (uint160 sqrtP,,,) = poolManager.getSlot0(key.toId());
        assertGt(sqrtP, TickMath.getSqrtPriceAtTick(240), "price above range");
        try this._decrease(id, 10_000 ether, 0, 0) {
            fail();
        } catch (bytes memory err) {
            assertTrue(_contains(err, bytes("Early exit penalty exceeds withdrawal")), "clear message");
        }
        vm.warp(block.timestamp + WINDOW);
        _decrease(id, 10_000 ether, 0, 0);
    }

    /// An increase inside the window is checked on its principal only.
    function test_AntiJIT_posm_increaseInWindowSlippageOnPrincipalOnly() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        _swap(10 ether, true);
        // Cost of adding 100 ether of liquidity, measured with no fees involved (fresh position).
        uint256 snap = vm.snapshotState();
        uint256 b0 = c0.balanceOfSelf();
        uint256 b1 = c1.balanceOfSelf();
        _mint(-240, 240, 100 ether);
        uint256 cost0 = b0 - c0.balanceOfSelf();
        uint256 cost1 = b1 - c1.balanceOfSelf();
        vm.revertToState(snap);
        _increase(id, 100 ether, cost0 + 1, cost1 + 1);
    }

    /// PositionManager positions: owner = PositionManager, salt = bytes32(tokenId).
    function test_AntiJIT_posm_windowViewByTokenId() public {
        uint256 id = _mint(-240, 240, 10_000 ether);
        uint256 mintedAt = block.timestamp;
        _swap(10 ether, true);
        (uint256 fees0,) = _collect(id);
        (uint256 e, uint256 d0,) =
            hook.getLiquidityWindow(key.toId(), address(positionManager), -240, 240, bytes32(id));
        assertEq(e, mintedAt + WINDOW);
        assertEq(d0, fees0);
        (e,,) = hook.getLiquidityWindow(key.toId(), address(positionManager), -240, 240, bytes32(id + 1));
        assertEq(e, 0, "another tokenId has its own window");
    }
}
