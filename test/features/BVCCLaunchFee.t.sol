// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {EasyPosm} from "../utils/libraries/EasyPosm.sol";

uint160 constant HOOK_FLAGS = uint160(
    Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
        | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
);

/// @notice v5 launch fee (anti-sniper): starts automatically with the first liquidity added to a
///         pool. For 5 minutes the LP fee falls linearly from 80 % to the normal fee; all of it
///         goes to LPs (no hook fee). Emergency mode turns it off.
contract BVCCLaunchFeeTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant LAUNCH_TOPIC = keccak256("LaunchStarted(bytes32,uint256)");
    uint256 internal constant DURATION = 5 minutes;
    uint256 internal constant START_FEE = 800_000;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    PoolKey internal pk;
    uint256 internal t0 = 1_000_000;

    function setUp() public {
        vm.warp(t0);
        vm.txGasPrice(1 gwei);
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(manager, admin), address(HOOK_FLAGS));
        hook = BVCCDynamicFeeHook(payable(address(HOOK_FLAGS)));
        (pk,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
    }

    function _addLiquidity(int256 liq, bytes32 salt) internal {
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: liq, salt: salt}), ZERO_BYTES
        );
    }

    function _quote() internal view returns (uint24 lp, uint256 hookPpm, uint256 total) {
        (, lp, hookPpm, total,,) = hook.quoteSwapFee(pk, address(0xBEEF), true);
    }

    /// Normal fee F for this pool, measured after the launch window.
    function _normalF() internal returns (uint24 f) {
        uint256 snap = vm.snapshotState();
        vm.warp(t0 + DURATION);
        (f,,,,,) = hook.quoteSwapFee(pk, address(0xBEEF), true);
        vm.revertToState(snap);
    }

    /// Normal total the swapper pays (LP 0.9 F + hook fee). The launch fee falls to it.
    function _normalTotal() internal returns (uint256 total) {
        uint256 snap = vm.snapshotState();
        vm.warp(t0 + DURATION);
        (,, total) = _quote();
        vm.revertToState(snap);
    }

    function test_Launch_noLaunchBeforeLiquidity() public {
        (uint24 lp, uint256 hookPpm,) = _quote();
        assertLt(lp, 100_000, "normal fee before any liquidity");
        assertGt(hookPpm, 0);
    }

    function test_Launch_startsWithFirstLiquidity() public {
        vm.recordLogs();
        _addLiquidity(1000 ether, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == LAUNCH_TOPIC) {
                seen = true;
                assertEq(abi.decode(logs[i].data, (uint256)), t0 + DURATION, "ends 5 min later");
            }
        }
        assertTrue(seen);
        (uint24 lp, uint256 hookPpm, uint256 total) = _quote();
        assertEq(lp, START_FEE, "80 % at the start");
        assertEq(hookPpm, 0, "no hook fee during launch");
        assertEq(total, START_FEE);
    }

    function test_Launch_fallsLinearlyToNormal() public {
        _addLiquidity(1000 ether, 0);
        uint24 normal = _normalF();
        uint256 normalTotal = _normalTotal();
        uint256[4] memory at = [uint256(60), 150, 240, 299];
        for (uint256 i; i < at.length; i++) {
            vm.warp(t0 + at[i]);
            (uint24 lp,,) = _quote();
            uint256 expected = normalTotal + (START_FEE - normalTotal) * (DURATION - at[i]) / DURATION;
            assertEq(lp, expected, "linear");
        }
        vm.warp(t0 + DURATION);
        (uint24 lpEnd, uint256 hookEnd,) = _quote();
        assertEq(lpEnd, normal * 9 / 10, "normal LP fee (0.9 F) from minute 5");
        assertGt(hookEnd, 0, "hook fee back after the launch");
    }

    /// Later adds (or other LPs) never restart the launch.
    function test_Launch_laterAddsDoNotRestart() public {
        _addLiquidity(1000 ether, 0);
        uint24 normal = _normalF() * 9 / 10;
        vm.warp(t0 + DURATION + 1);
        _addLiquidity(1000 ether, bytes32(uint256(1)));
        _addLiquidity(-1000 ether, 0);
        _addLiquidity(1000 ether, 0);
        (uint24 lp,,) = _quote();
        assertEq(lp, normal);
    }

    /// A sniper buying in the first block with no slippage limit pays 80 % to the LPs; the hook
    /// takes nothing.
    function test_Launch_sniperPaysLpsNotHook() public {
        _addLiquidity(1000 ether, 0);
        uint256 hookBal0 = currency0.balanceOf(address(hook));
        uint256 hookBal1 = currency1.balanceOf(address(hook));
        uint256 hookClaim0 = hook.accruedInputClaimFees(Currency.unwrap(currency0));
        uint256 hookClaim1 = hook.accruedInputClaimFees(Currency.unwrap(currency1));

        uint256 snap = vm.snapshotState();
        vm.warp(t0 + DURATION);
        BalanceDelta normalOut = swap(pk, true, -int256(1 ether), ZERO_BYTES);
        vm.revertToState(snap);

        BalanceDelta sniperOut = swap(pk, true, -int256(1 ether), ZERO_BYTES);
        assertLt(uint256(int256(sniperOut.amount1())), uint256(int256(normalOut.amount1())) * 21 / 100, "~80 % lost");
        assertEq(currency0.balanceOf(address(hook)), hookBal0, "no hook fee");
        assertEq(currency1.balanceOf(address(hook)), hookBal1, "no hook fee");
        assertEq(hook.accruedInputClaimFees(Currency.unwrap(currency0)), hookClaim0, "no hook fee claim");
        assertEq(hook.accruedInputClaimFees(Currency.unwrap(currency1)), hookClaim1, "no hook fee claim");

        // The LP gets it: removing after the windows returns far more token0 than it put in.
        vm.warp(t0 + 1 hours);
        BalanceDelta lpOut = modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: -1000 ether, salt: 0}), ZERO_BYTES
        );
        assertGt(lpOut.amount0(), 0);
    }

    function test_Launch_exactOutputDuringLaunch() public {
        _addLiquidity(1000 ether, 0);
        BalanceDelta d = swap(pk, true, int256(0.1 ether), ZERO_BYTES);
        assertEq(d.amount1(), int128(0.1 ether));
        assertGt(uint256(int256(-d.amount0())), 0.45 ether, "input ~5x the output at 80 %");
        assertEq(manager.balanceOf(address(hook), currency0.toId()), 0, "no hook claim");
    }

    function test_Launch_emergencyModeTurnsItOff() public {
        _addLiquidity(1000 ether, 0);
        vm.prank(admin);
        hook.activateEmergencyMode(pk);
        (uint24 lp, uint256 hookPpm,) = _quote();
        assertLt(lp, 100_000);
        assertGt(hookPpm, 0);
        BalanceDelta d = swap(pk, true, -int256(1 ether), ZERO_BYTES);
        assertGt(uint256(int256(d.amount1())), 0.9 ether);
    }

    /// The swapper's total never drops below the normal total, even in the last seconds
    /// and with the highest F.
    function test_Launch_totalNeverBelowNormalAtTheEnd() public {
        vm.prank(admin);
        hook.scheduleBaseFee(pk, 20_000); // highest base fee, before the first liquidity
        t0 += 6 hours;
        vm.warp(t0);
        vm.prank(admin);
        hook.executeBaseFee(pk);
        _addLiquidity(1000 ether, 0);
        uint256 normalTotal = _normalTotal();
        for (uint256 s_ = DURATION - 3; s_ < DURATION; s_++) {
            vm.warp(t0 + s_);
            (,, uint256 total) = _quote();
            assertGe(total, normalTotal, "never below normal");
        }
    }

    /// FeeCalculated reports no hook fee during the launch.
    function test_Launch_eventShowsNoHookFee() public {
        _addLiquidity(1000 ether, 0);
        vm.recordLogs();
        swap(pk, true, -int256(1 ether), ZERO_BYTES);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("FeeCalculated(bytes32,address,uint24,uint24,uint24,uint256,uint256,string,bool,string)");
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == topic) {
                (,, uint24 lpFee, uint256 hookPpm,,,,) =
                    abi.decode(logs[i].data, (uint24, uint24, uint24, uint256, uint256, string, bool, string));
                assertEq(lpFee, START_FEE);
                assertEq(hookPpm, 0);
                seen = true;
            }
        }
        assertTrue(seen);
    }

    function test_Launch_getLaunchStart() public {
        assertEq(hook.getLaunchStart(pk.toId()), 0);
        _addLiquidity(1000 ether, 0);
        assertEq(hook.getLaunchStart(pk.toId()), t0);
    }

    function test_Launch_quoteMatchesChargedLpFee() public {
        _addLiquidity(1000 ether, 0);
        vm.warp(t0 + 100);
        (uint24 lp,,) = _quote();
        vm.recordLogs();
        swap(pk, true, -int256(1 ether), ZERO_BYTES);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 coreSwap = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == coreSwap) {
                (,,,,, uint24 fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                assertEq(fee, lp, "PoolManager charged the quoted LP fee");
                seen = true;
            }
        }
        assertTrue(seen);
    }

    /// The fee is always between the normal fee and 80 %, and never rises over time.
    function testFuzz_Launch_boundedAndDecreasing(uint256 a, uint256 b) public {
        _addLiquidity(1000 ether, 0);
        uint24 normal = _normalF() * 9 / 10;
        a = bound(a, 0, 2 * DURATION);
        b = bound(b, a, 2 * DURATION);
        vm.warp(t0 + a);
        (uint24 fa,,) = _quote();
        vm.warp(t0 + b);
        (uint24 fb,,) = _quote();
        assertLe(fa, START_FEE);
        assertGe(fb, normal);
        assertGe(fa, fb, "never rises");
    }
}

/// With Uniswap's real router and PositionManager: a buyer with a slippage limit is protected
/// (the swap reverts instead of paying 80 %); a sniper with no limit pays.
contract BVCCLaunchFeeRouterTest is BaseTest {
    using EasyPosm for *;

    BVCCDynamicFeeHook internal hook;
    PoolKey internal key;

    function setUp() public {
        vm.warp(1_000_000);
        vm.txGasPrice(1 gwei);
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(poolManager, address(0xA11CE)), address(HOOK_FLAGS));
        hook = BVCCDynamicFeeHook(payable(address(HOOK_FLAGS)));
        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        positionManager.mint(
            key, -6000, 6000, 1000 ether, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    function test_Launch_buyerWithSlippageLimitIsProtected() public {
        // 1 % slippage on a 1-token buy at price 1.
        vm.expectRevert();
        swapRouter.swapExactTokensForTokens(1 ether, 0.98 ether, true, key, "", address(this), block.timestamp);
    }

    function test_Launch_sniperWithoutLimitPays() public {
        BalanceDelta d =
            swapRouter.swapExactTokensForTokens(1 ether, 0, true, key, "", address(this), block.timestamp);
        assertLt(uint256(int256(d.amount1())), 0.21 ether);
    }
}
