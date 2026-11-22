// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice Volume and price snapshots: no raw-volume threshold and no lite mode.
///         - every swap is counted in volume, always in token0 units;
///         - price snapshots are taken in every pool (volatility works without a volume gate);
///         - the volume multiplier builds up over MIN_VOLUME_HOURS (6) closed hours, not ~30 h;
///         - snapshots lose weight with age: full up to 1 h, none from 2 h.
contract BVCCVolumeSnapshotsTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    PoolKey internal pk;
    PoolId internal pid;
    uint256 internal bn = 100;
    uint256 internal ts = 1_000_000;
    uint256 internal originSeq = 1;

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
        // The test chain is not in the built-in list: give it the generic gas tiers.
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        (pk, pid) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        _advance(0, 5 minutes); // v5: skip the launch fee window
    }

    // ------------------------------------------------------------------ helpers

    function _advance(uint256 blocks, uint256 secs) internal {
        bn += blocks;
        ts += secs;
        vm.roll(bn);
        vm.warp(ts);
    }

    /// @dev Exact-input swap from a fresh tx.origin so cooldown never interferes.
    function _swap(PoolKey memory k, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta d) {
        address origin = address(uint160(0x5000 + originSeq++));
        uint256 before0 = hook.accruedInputClaimFees(Currency.unwrap(k.currency0)); // fee kept as claims
        vm.prank(address(this), origin);
        d = swap(k, zeroForOne, -int256(amountIn), ZERO_BYTES);
        lastHookFee0 = hook.accruedInputClaimFees(Currency.unwrap(k.currency0)) - before0;
    }

    uint256 internal lastHookFee0;

    /// @dev Gross token0 of the last swap: what the swapper paid in, or what the pool paid out
    ///      before the hook fee (exact-input takes the hook fee from the output).
    function _abs0(BalanceDelta d) internal view returns (uint256) {
        int128 a = d.amount0();
        return a < 0 ? uint256(uint128(-a)) : uint256(uint128(a)) + lastHookFee0;
    }

    function _vol(PoolId id) internal view returns (uint256 current, uint256 past, uint256 lastHour, uint8 hoursRec) {
        (current, past, lastHour, hoursRec,) = hook.poolVolumes(id);
    }

    function _snapshots(PoolKey memory k) internal view returns (uint256 n) {
        (,,,, n,,) = hook.getPoolStats(k);
    }

    /// @dev F before the reversal surcharge (exact below the cap).
    function _fee() internal view returns (uint24 f) {
        uint24 rev;
        (f,,,,, rev) = hook.quoteSwapFee(pk, address(0xBEEF), true);
        f -= rev;
    }

    // ------------------------------------------------------------------ every swap counts

    /// Two swaps 301 s apart are both counted.
    function test_Volume_everySwapIsCounted() public {
        BalanceDelta a = _swap(pk, true, 0.001 ether);
        _advance(1, 301);
        BalanceDelta b = _swap(pk, true, 0.1 ether);
        (uint256 current,,,) = _vol(pid);
        assertEq(current, _abs0(a) + _abs0(b), "both swaps in volume");
    }

    /// Dust swaps with a zero hook fee are counted too.
    function test_Volume_dustSwapWithZeroHookFeeIsCounted() public {
        BalanceDelta d = _swap(pk, true, 1000);
        assertEq(hook.accruedInputClaimFees(Currency.unwrap(currency1)), 0, "hook fee rounds to 0");
        (uint256 current,,,) = _vol(pid);
        assertEq(current, _abs0(d));
        assertGt(current, 0);
    }

    /// Volume is counted at extreme gas too.
    function test_Volume_extremeGasSwapIsCounted() public {
        vm.txGasPrice(10_000 gwei);
        (,,,,,, string memory level) = hook.getPoolStats(pk);
        assertEq(keccak256(bytes(level)), keccak256("EXTREME"), "runs at the extreme tier");
        BalanceDelta d = _swap(pk, true, 0.01 ether);
        (uint256 current,,,) = _vol(pid);
        assertEq(current, _abs0(d));
    }

    // ------------------------------------------------------------------ one unit, token0

    /// Both directions add the token0 amount of the swap.
    function test_Volume_bothDirectionsCountInToken0() public {
        BalanceDelta a = _swap(pk, true, 1 ether); // token0 in
        uint256 ga = _abs0(a);
        BalanceDelta b = _swap(pk, false, 1 ether); // token0 out
        uint256 gb = _abs0(b);
        assertLt(a.amount0(), 0);
        assertGt(b.amount0(), 0);
        (uint256 current,,,) = _vol(pid);
        assertEq(current, ga + gb);
    }

    /// 6-decimal / 18-decimal pool: the token0 unit is the same in both directions, so a swap
    /// in either direction of the same economic size adds about the same volume.
    function test_Volume_sixDecimalPoolSameUnitBothDirections() public {
        (PoolKey memory k, PoolId id, bool sixIs0) = _sixEighteenPool();
        // ~1 whole token each way at price 1:1 (human).
        uint256 sixIn = 1e6;
        uint256 eighteenIn = 1e18;
        BalanceDelta a = _swap(k, sixIs0, sixIn); // six -> eighteen
        (uint256 afterA,,,) = _vol(id);
        assertEq(afterA, _abs0(a));
        BalanceDelta b = _swap(k, !sixIs0, eighteenIn); // eighteen -> six
        (uint256 afterB,,,) = _vol(id);
        uint256 va = afterA;
        uint256 vb = afterB - afterA;
        assertEq(vb, _abs0(b));
        // Same economic size -> within 2 % of each other (fees and price impact).
        assertApproxEqRel(va, vb, 0.02e18, "same unit both directions");
    }

    // ------------------------------------------------------------------ snapshots everywhere

    /// The first small swap already takes a snapshot.
    function test_Snapshots_firstSmallSwapTakesSnapshot() public {
        assertEq(_snapshots(pk), 0);
        _swap(pk, true, 0.001 ether);
        assertEq(_snapshots(pk), 1, "snapshot without volume threshold");
        _advance(1, 899);
        _swap(pk, true, 0.001 ether);
        assertEq(_snapshots(pk), 1, "15 min spacing kept");
        _advance(1, 1);
        _swap(pk, true, 0.001 ether);
        assertEq(_snapshots(pk), 2);
    }

    /// Volatility now acts in a low-volume pool: a ~2 % price move raises F within minutes.
    function test_Snapshots_volatilityActsInLowVolumePool() public {
        _swap(pk, true, 0.001 ether); // snapshot at ~1:1
        uint24 calm = _fee();
        _advance(1, 60);
        _swap(pk, false, 30 ether); // move price up ~6 %
        _advance(1, 60);
        uint24 moved = _fee();
        assertGt(moved, calm, "volatility multiplier active");
        assertEq(moved, uint24(uint256(hook.getPoolBaseFee(pk)) * 4), "x4 band (volume still x1)");
    }

    /// A move during emergency mode is recent: it counts in full afterwards.
    function test_Snapshots_oldSnapshotStillCounts() public {
        _swap(pk, true, 0.001 ether); // snapshot at ~1:1
        _advance(1, 4 hours);
        vm.prank(admin);
        hook.activateEmergencyMode(pk); // dynamic off, snapshots continue
        _swap(pk, false, 30 ether); // price moves ~6 % during the emergency
        vm.prank(admin);
        hook.deactivateEmergencyMode(pk);
        // x4 volatility; volume x1.4 at 4/6 strength after 4 closed hours (x1.2666).
        assertEq(_fee(), uint24((uint256(hook.getPoolBaseFee(pk)) * ((40_000 * 12_666) / 10_000)) / 10_000), "move during emergency still charged");
    }

    /// Snapshots cap at 4 and per-swap gas stays bounded now that
    /// every swap writes volume and every pool takes snapshots.
    function test_Snapshots_snapshotsCapAtFourAndGasBounded() public {
        uint256 minGas = type(uint256).max;
        uint256 maxGas;
        for (uint256 i; i < 20; ++i) {
            _advance(1, 901);
            uint256 g = gasleft();
            _swap(pk, i % 2 == 0, 0.01 ether);
            g -= gasleft();
            if (i < 4) continue; // the first 4 swaps create the 4 snapshot slots (cold writes)
            if (g < minGas) minGas = g;
            if (g > maxGas) maxGas = g;
        }
        assertEq(_snapshots(pk), 4);
        assertLt(maxGas - minGas, 100_000, "sample variation only, not a formal gas bound");
        emit log_named_uint("v5 swap gas min", minGas);
        emit log_named_uint("v5 swap gas max", maxGas);
    }

    // ------------------------------------------------------------------ cold start

    /// The first swap opens the first hour without recording an empty one.
    function test_Snapshots_firstSwapDoesNotRecordEmptyHour() public {
        _swap(pk, true, 0.01 ether);
        (,, uint256 lastHour, uint8 hoursRec) = _vol(pid);
        assertEq(hoursRec, 0);
        assertEq(lastHour, ts);
    }

    /// With one swap per hour the volume multiplier is ready
    /// after 6 hours and changes F.
    function test_Snapshots_volumeMultiplierReadyAfterSixHours() public {
        for (uint256 h; h < 6; ++h) {
            _swap(pk, h % 2 == 0, 0.01 ether);
            (,,, bool readyBefore,,,) = hook.getPoolStats(pk);
            assertFalse(readyBefore, "not ready before 6 h");
            _advance(300, 1 hours);
        }
        _swap(pk, true, 0.01 ether);
        (,,, bool ready,,,) = hook.getPoolStats(pk);
        (,,, uint8 hoursRec) = _vol(pid);
        assertEq(hoursRec, 6);
        assertTrue(ready, "ready at 6 h, not 30 h");

        // Same price, different volume in the current hour -> different F.
        uint256 snap = vm.snapshotState();
        uint24 quiet = _fee();
        vm.revertToState(snap);
        for (uint256 i; i < 10; ++i) {
            _swap(pk, i % 2 == 0, 0.01 ether);
        }
        uint24 busy = _fee();
        assertGt(busy, quiet, "high current-hour volume raises F");
    }

    // ------------------------------------------------------------------ fuzz

    /// Any sequence of swaps adds exactly the sum of |amount0| within the hour.
    function testFuzz_Volume_volumeIsSumOfToken0(uint8 n, uint256 seed) public {
        n = uint8(bound(n, 1, 12));
        uint256 expected;
        for (uint256 i; i < n; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            bool dir = seed & 1 == 0;
            uint256 amt = bound(seed >> 1, 1000, 2 ether);
            BalanceDelta d = _swap(pk, dir, amt);
            expected += _abs0(d);
            _advance(1, 12);
        }
        (uint256 current,,,) = _vol(pid);
        assertEq(current, expected);
    }

    // ------------------------------------------------------------------ pools

    function _sixEighteenPool() internal returns (PoolKey memory k, PoolId id, bool sixIs0) {
        MockERC20 six = new MockERC20("Six", "SIX", 6);
        MockERC20 eighteen = new MockERC20("Eighteen", "EIGHTEEN", 18);
        six.mint(address(this), 1_000_000_000e6);
        eighteen.mint(address(this), 1_000_000_000e18);
        six.approve(address(modifyLiquidityRouter), type(uint256).max);
        six.approve(address(swapRouter), type(uint256).max);
        eighteen.approve(address(modifyLiquidityRouter), type(uint256).max);
        eighteen.approve(address(swapRouter), type(uint256).max);
        sixIs0 = address(six) < address(eighteen);
        Currency c0 = Currency.wrap(sixIs0 ? address(six) : address(eighteen));
        Currency c1 = Currency.wrap(sixIs0 ? address(eighteen) : address(six));
        // Human price 1:1 -> raw price 1e12 (six is 0) or 1e-12 (eighteen is 0).
        uint160 sqrtP = sixIs0 ? uint160(uint256(1e6) * (uint256(2) ** 96)) : uint160((uint256(2) ** 96) / 1e6);
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtP);
        int24 center = (tick / 60) * 60;
        (k, id) = initPool(c0, c1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, sqrtP);
        modifyLiquidityRouter.modifyLiquidity(
            k,
            ModifyLiquidityParams({tickLower: center - 6000, tickUpper: center + 6000, liquidityDelta: 1e20, salt: 0}),
            ZERO_BYTES
        );
        _advance(0, 5 minutes); // v5: skip the launch fee window
    }
}
