// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice Reversal surcharge: works without identity (tx.origin or sender rotation does not help).
contract BVCCReversalSurchargeTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);

    address internal constant BOT = address(0xB070);
    address internal constant VICTIM = address(0xC71C7);
    address internal constant OTHER_ORIGIN = address(0xB071);
    bytes32 internal constant CORE_SWAP_TOPIC = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    uint128 internal constant CONCENTRATED_LIQUIDITY = 150 ether;
    uint128 internal constant FULL_LIQUIDITY = 0.01 ether;
    uint256 internal constant OPEN_INPUT0 = 1 ether;
    uint256 internal constant VICTIM_INPUT0 = 0.1 ether;
    uint24 internal constant BASE = 2500;

    PoolKey internal h13Key;
    PoolId internal h13Id;
    MockERC20 internal token0;
    MockERC20 internal token1;
    int24 internal spacing;
    int24 internal concLower;
    int24 internal concUpper;
    // Tracked explicitly: under via-ir, block.number/timestamp reads can be cached within a
    // function, so `vm.roll(block.number + 1)` repeated in one function may not advance.
    uint256 internal bn;
    uint256 internal ts;

    struct Leg {
        int24 tickBefore;
        int24 tickAfter;
        uint24 appliedFee;
        uint256 input;
        uint256 output;
        uint256 hookFee;
    }

    function setUp() public {
        ts = 1_000_000;
        bn = 100;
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
        // v5 anti-JIT: these tests use 120-240 tick ranges; the default minimum is 400. Lower it
        // to the smallest allowed value so the existing economics stay unchanged.
        vm.prank(admin);
        hook.setMinRangeWidth(100);
    }

    // ------------------------------------------------------------------ helpers

    function _setupPool(int24 _spacing, int24 lower, int24 upper) internal {
        spacing = _spacing;
        concLower = lower;
        concUpper = upper;
        token0 = MockERC20(Currency.unwrap(currency0));
        token1 = MockERC20(Currency.unwrap(currency1));
        (h13Key, h13Id) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, _spacing, SQRT_PRICE_1_1);
        // Every pool takes price snapshots, so the large moves below would also trigger the
        // volatility multiplier. Pause it to measure the reversal surcharge alone.
        vm.prank(admin);
        hook.pauseDynamicFees(h13Key);
        modifyLiquidityRouter.modifyLiquidity(
            h13Key,
            ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(_spacing),
                tickUpper: TickMath.maxUsableTick(_spacing),
                liquidityDelta: int128(FULL_LIQUIDITY),
                salt: bytes32(0)
            }),
            ZERO_BYTES
        );
        modifyLiquidityRouter.modifyLiquidity(
            h13Key,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int128(CONCENTRATED_LIQUIDITY), salt: bytes32(0)
            }),
            ZERO_BYTES
        );
        _advance(0, 5 minutes); // v5: skip the launch fee window
        _fund(BOT);
        _fund(VICTIM);
    }

    function _setupOriginalPool() internal {
        _setupPool(120, -120, 120);
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000 ether);
        token1.mint(who, 1_000 ether);
        vm.startPrank(who);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _advance(uint256 blocks, uint256 secs) internal {
        bn += blocks;
        ts += secs;
        vm.roll(bn);
        vm.warp(ts);
        assertEq(block.number, bn, "roll applied");
    }

    /// @dev v5 fee model: the PoolManager charges LPs 9/10 of the final fee F.
    function _lp(uint256 finalFee) internal pure returns (uint24) {
        return uint24(finalFee * 9 / 10);
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(h13Id);
    }

    function _appliedFee() internal returns (uint24 fee) {
        return _appliedFeeFrom(vm.getRecordedLogs());
    }

    /// @dev FeeCalculated must report what was charged: (F, LP fee, hook ppm).
    function _feeEventFrom(Vm.Log[] memory entries) internal view returns (uint24 f, uint24 lp, uint256 hookPpm) {
        bytes32 topic = keccak256("FeeCalculated(bytes32,address,uint24,uint24,uint24,uint256,uint256,string,bool,string)");
        bool found;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].emitter != address(hook) || entries[i].topics[0] != topic) continue;
            (, f, lp, hookPpm) = abi.decode(entries[i].data, (uint24, uint24, uint24, uint256));
            found = true;
        }
        assertTrue(found, "FeeCalculated absent");
    }

    function _appliedFeeFrom(Vm.Log[] memory entries) internal view returns (uint24 fee) {
        bool found;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].emitter != address(manager) || entries[i].topics.length == 0) continue;
            if (entries[i].topics[0] != CORE_SWAP_TOPIC) continue;
            (,,,,, fee) = abi.decode(entries[i].data, (int128, int128, uint160, uint128, int24, uint24));
            found = true;
        }
        assertTrue(found, "PoolManager Swap event absent");
    }

    /// @dev Expected LP fee from the hook's own views; checked against the PoolManager event.
    function _expectedFee(address origin, bool zeroForOne) internal view returns (uint24) {
        (uint24 previewed,,,,, uint24 quotedRev) = hook.quoteSwapFee(h13Key, origin, zeroForOne);
        previewed -= quotedRev; // F before the reversal surcharge (exact below the cap)
        (uint24 reversal,) = hook.previewReversalPenalty(h13Key, zeroForOne);
        uint256 total = uint256(previewed) + reversal;
        return _lp(total > 68_181 ? 68_181 : total);
    }

    /// @dev Exact-input swap paid by `payer` with tx.origin `origin`.
    function _swap(address payer, address origin, bool zeroForOne, uint256 amountIn) internal returns (Leg memory leg) {
        uint24 expected = _expectedFee(origin, zeroForOne);
        (, uint24 quotedLp, uint256 quotedHookPpm, uint256 quotedTotal,,) =
            hook.quoteSwapFee(h13Key, origin, zeroForOne);
        MockERC20 tin = zeroForOne ? token0 : token1;
        MockERC20 tout = zeroForOne ? token1 : token0;
        uint256 inBefore = tin.balanceOf(payer);
        uint256 outBefore = tout.balanceOf(payer);
        uint256 hookBefore = hook.accruedInputClaimFees(address(tout)); // fee kept as claims
        leg.tickBefore = _tick();
        vm.recordLogs();
        vm.prank(payer, origin);
        swap(h13Key, zeroForOne, -int256(amountIn), ZERO_BYTES);
        Vm.Log[] memory entries = vm.getRecordedLogs();
        leg.appliedFee = _appliedFeeFrom(entries);
        assertEq(leg.appliedFee, expected, "applied LP fee != preview");
        (uint24 evF, uint24 evLp, uint256 evHookPpm) = _feeEventFrom(entries);
        assertEq(evLp, leg.appliedFee, "event LP fee != charged");
        assertEq(evLp, uint24(uint256(evF) * 9 / 10), "event LP fee = 0.9F");
        assertEq(evHookPpm, quotedHookPpm, "event hook ppm != quote");
        leg.tickAfter = _tick();
        leg.input = inBefore - tin.balanceOf(payer);
        leg.output = tout.balanceOf(payer) - outBefore;
        leg.hookFee = hook.accruedInputClaimFees(address(tout)) - hookBefore;
        // The full quote must match what was charged: LP fee on input, hook fee on gross output.
        assertEq(quotedLp, leg.appliedFee, "quote LP fee != charged");
        assertEq(leg.hookFee, (leg.output + leg.hookFee) * quotedHookPpm / 1e6, "quote hook fee != charged");
        assertEq(quotedTotal, uint256(quotedLp) + quotedHookPpm, "quote total");
    }

    /// @dev Bot sells all token1 it got from the open, paying from BOT with tx.origin `origin`.
    function _closeAll(address origin, uint256 token1Amount) internal returns (Leg memory) {
        return _swap(BOT, origin, false, token1Amount);
    }

    function _log(string memory label, Leg memory leg) internal {
        emit log_named_string("leg", label);
        emit log_named_int("  tick before", leg.tickBefore);
        emit log_named_int("  tick after", leg.tickAfter);
        emit log_named_uint("  applied LP fee ppm", leg.appliedFee);
        emit log_named_uint("  input raw", leg.input);
        emit log_named_uint("  output raw", leg.output);
        emit log_named_uint("  hook fee raw", leg.hookFee);
    }

    /// @dev open (BOT) -> victim -> close; returns bot PnL in token0 and the close leg.
    ///      The close waits `closeDelaySecs`, with one block every 2 seconds (L2 cadence).
    function _sandwich(address closeOrigin, uint256 closeDelaySecs, bool withVictim)
        internal
        returns (int256 pnl0, Leg memory open, Leg memory victim, Leg memory close)
    {
        uint256 bot0 = token0.balanceOf(BOT);
        uint256 bot1 = token1.balanceOf(BOT);
        open = _swap(BOT, BOT, true, OPEN_INPUT0);
        if (withVictim) victim = _swap(VICTIM, VICTIM, true, VICTIM_INPUT0);
        if (closeDelaySecs > 0) _advance(closeDelaySecs / 2 + 1, closeDelaySecs);
        close = _closeAll(closeOrigin, token1.balanceOf(BOT) - bot1);
        assertEq(token1.balanceOf(BOT), bot1, "token1 inventory closed");
        pnl0 = int256(token0.balanceOf(BOT)) - int256(bot0);
    }

    // ------------------------------------------------------------------ sandwich from a rotated origin

    /// @notice Sandwich closed from a different tx.origin still pays the reversal surcharge.
    function test_Reversal_rotatedOriginCloseIsPenalized() public {
        _setupOriginalPool();
        (int256 pnl0, Leg memory open, Leg memory victim, Leg memory close) = _sandwich(OTHER_ORIGIN, 0, true);
        _log("bot open", open);
        _log("victim", victim);
        _log("bot close, other origin", close);
        emit log_named_int("bot PnL token0 raw, v5 rotated origin", pnl0);

        assertEq(open.appliedFee, _lp(BASE), "open moves away from anchor");
        assertEq(victim.appliedFee, _lp(BASE), "victim moves away from anchor");
        assertGt(uint256(int256(close.tickBefore) * -1), 10_000, "displacement is tier 2");
        assertEq(close.appliedFee, _lp(BASE + 25_000), "rotated origin pays tier-2 reversal");
    }

    function test_Reversal_sameOriginPaysCooldownPlusReversal() public {
        _setupOriginalPool();
        (int256 pnl0,,, Leg memory close) = _sandwich(BOT, 0, true);
        _log("bot close, same origin", close);
        emit log_named_int("bot PnL token0 raw, v5 same origin", pnl0);
        assertEq(close.appliedFee, _lp(BASE + 25_000 + 25_000), "cooldown and reversal are summed");
    }

    function test_Reversal_noVictimRoundTripLosesMore() public {
        _setupOriginalPool();
        uint256 snap = vm.snapshotState();
        (int256 withVictim,,,) = _sandwich(OTHER_ORIGIN, 0, true);
        vm.revertToState(snap);
        (int256 noVictim,,, Leg memory close) = _sandwich(OTHER_ORIGIN, 0, false);
        emit log_named_int("bot PnL token0 raw, v5 no victim", noVictim);
        emit log_named_int("bot PnL token0 raw, v5 victim", withVictim);
        assertEq(close.appliedFee, _lp(BASE + 25_000));
        assertLt(noVictim, 0, "pure manipulation round trip loses");
    }

    /// @notice Same sandwich on the usual 60 tickSpacing.
    function test_Reversal_tickSpacing60RotatedOrigin() public {
        _setupPool(60, -120, 120);
        (int256 pnl0,,, Leg memory close) = _sandwich(OTHER_ORIGIN, 0, true);
        _log("bot close, spacing 60, other origin", close);
        emit log_named_int("bot PnL token0 raw, spacing 60, v5 rotated origin", pnl0);
        assertEq(close.appliedFee, _lp(BASE + 25_000));
    }

    // ------------------------------------------------------------------ window in seconds

    /// @dev Moves time to the given offset (0-11) inside a 12-second bucket, one block later.
    function _alignInBucket(uint256 offset) internal {
        uint256 target = (ts / 12 + 1) * 12 + offset;
        _advance(1, target - ts);
        assertEq(block.timestamp % 12, offset, "aligned");
    }

    /// @notice Closing 5 blocks later on a 2-second chain (10 s) does not escape.
    function test_Reversal_closeFiveFastBlocksLaterIsPenalized() public {
        _setupOriginalPool();
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _swap(VICTIM, VICTIM, true, VICTIM_INPUT0);
        _advance(5, 10);
        Leg memory close = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(BASE + 25_000), "5 blocks in 10 s: anchor still alive");
    }

    /// @notice Many blocks inside 60 seconds (BNB-like cadence) do not expire the anchor.
    function test_Reversal_closeManyBlocksWithin60sIsPenalized() public {
        _setupOriginalPool();
        uint256 bot1 = token1.balanceOf(BOT);
        _alignInBucket(11); // open at the last second of its bucket: the tightest case
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _swap(VICTIM, VICTIM, true, VICTIM_INPUT0);
        _advance(80, 60);
        Leg memory close = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(BASE + 25_000), "covered for at least 60 s");
    }

    /// @notice Coverage ends when the anchor's bucket is 6 buckets old (60-72 s after the move).
    function test_Reversal_coverageEndsAfterSixBuckets() public {
        _setupOriginalPool();
        uint256 snap = vm.snapshotState();
        uint256 bot1 = token1.balanceOf(BOT);
        _alignInBucket(0); // open at the first second of its bucket: the longest case
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _advance(30, 71); // last second of the 6th bucket
        Leg memory inside = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(inside.appliedFee, _lp(BASE + 25_000), "71 s: still covered");

        vm.revertToState(snap);
        ts = vm.getBlockTimestamp();
        bn = block.number;
        _alignInBucket(0);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _advance(30, 72);
        Leg memory outside = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(outside.appliedFee, _lp(BASE), "72 s: anchor expired");
    }

    /// @notice A sliding window: swaps in later buckets do not reset the older anchor.
    function test_Reversal_slidingWindowCannotBeResetByInterveningSwaps() public {
        _setupOriginalPool();
        uint256 bot1 = token1.balanceOf(BOT);
        _alignInBucket(11);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        for (uint256 i = 1; i <= 4; ++i) {
            _advance(6, 12);
            // Attacker-controlled dust swaps in the same direction to create new anchors.
            _swap(VICTIM, address(uint160(0xD000 + i)), true, 1e9);
        }
        _advance(6, 12); // 60 s after the open
        Leg memory close = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(BASE + 25_000), "first anchor still applies at +60 s");
    }

    /// @notice Splitting the close among many origins does not avoid the surcharge.
    function test_Reversal_splitCloseAcrossOriginsStillPays() public {
        _setupOriginalPool();
        uint256 bot0 = token0.balanceOf(BOT);
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _swap(VICTIM, VICTIM, true, VICTIM_INPUT0);
        uint256 got = token1.balanceOf(BOT) - bot1;
        uint256 piece = got / 10;
        uint256 unpenalized;
        for (uint256 i; i < 10; ++i) {
            uint256 amount = i == 9 ? token1.balanceOf(BOT) - bot1 : piece;
            Leg memory leg = _swap(BOT, address(uint160(0xE000 + i)), false, amount);
            if (leg.appliedFee == BASE) unpenalized += amount;
        }
        int256 pnl0 = int256(token0.balanceOf(BOT)) - int256(bot0);
        emit log_named_int("bot PnL token0 raw, close split in 10 origins", pnl0);
        emit log_named_uint("token1 closed without surcharge raw", unpenalized);
        // v1 let most pieces through (price already within 300 ticks of the anchor) and kept
        // ~0.0966 profit. v2 measures from the farthest point reached, so every piece pays.
        assertEq(unpenalized, 0, "v2: no piece of the close escapes the surcharge");
        assertLe(pnl0, 76189759644980297 + 1e12, "v2: split is no better than one close");
    }

    /// @notice v2: the surcharge depends on the farthest point, not on the current price.
    function test_Reversal_pieceNearAnchorPaysWhenPriceWentFar() public {
        _setupOriginalPool();
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        uint256 got = token1.balanceOf(BOT) - bot1;
        _swap(BOT, address(0xE001), false, got / 10); // back near the anchor
        assertLt(uint256(-int256(_tick())), 300, "price already within 300 ticks");
        Leg memory rest = _swap(BOT, address(0xE002), false, token1.balanceOf(BOT) - bot1);
        assertEq(rest.appliedFee, _lp(BASE + 25_000), "farthest point was > 10,000 ticks away");
    }

    /// @notice Once the price crosses the anchor, further moves on the other side are not reversals.
    function test_Reversal_crossingAnchorEndsReversal() public {
        _setupOriginalPool();
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        // Push above the anchor, then keep buying token0 upward: not toward any anchor below.
        Leg memory up = _swap(VICTIM, address(0xA1), false, 0.5 ether);
        assertGt(_tick(), 0);
        Leg memory up2 = _swap(VICTIM, address(0xA2), false, 0.1 ether);
        emit log_named_uint("fee crossing anchor", up.appliedFee);
        assertEq(up2.appliedFee, _lp(BASE), "moving away from anchor 0 on the upper side");
    }

    // ------------------------------------------------------------------ thresholds and normal use

    function test_Reversal_tierBoundaries() public view {
        assertEq(hook.reversalPenaltyForDisplacement(0), 0);
        assertEq(hook.reversalPenaltyForDisplacement(299), 0);
        assertEq(hook.reversalPenaltyForDisplacement(300), 10_000);
        assertEq(hook.reversalPenaltyForDisplacement(10_000), 10_000);
        assertEq(hook.reversalPenaltyForDisplacement(10_001), 25_000);
        assertEq(hook.reversalPenaltyForDisplacement(887_272 * 2), 25_000);
    }

    /// @notice Tier 1 end-to-end: displace the deep part of the pool by 300..10,000 ticks.
    function test_Reversal_tier1MediumDisplacement() public {
        _setupPool(60, -6000, 6000);
        uint256 bot1 = token1.balanceOf(BOT);
        Leg memory open = _swap(BOT, BOT, true, 30 ether);
        uint256 displacement = uint256(-int256(open.tickAfter));
        emit log_named_uint("tier-1 displacement ticks", displacement);
        assertGe(displacement, 300);
        assertLe(displacement, 10_000);
        Leg memory close = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(BASE + 10_000), "tier 1 surcharge");
    }

    /// @notice A normal user who buys then sells a little (< 300 ticks) pays nothing extra.
    function test_Reversal_smallRoundTripFromAnotherOriginNotPenalized() public {
        _setupOriginalPool();
        Leg memory buy = _swap(VICTIM, VICTIM, true, 0.5 ether);
        assertLt(uint256(-int256(buy.tickAfter)), 300);
        Leg memory sell = _swap(BOT, OTHER_ORIGIN, false, 0.2 ether);
        assertEq(buy.appliedFee, _lp(BASE));
        assertEq(sell.appliedFee, _lp(BASE));
    }

    function test_Reversal_pauseAntiBotDisablesSurchargeButKeepsAnchors() public {
        _setupOriginalPool();
        vm.prank(admin);
        hook.pauseAntiBot(h13Key);
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _advance(2, 24);
        Leg memory paused = _swap(BOT, OTHER_ORIGIN, false, 1e12);
        assertEq(paused.appliedFee, _lp(BASE), "paused: no surcharge");
        vm.prank(admin);
        hook.unpauseAntiBot(h13Key);
        Leg memory resumed = _swap(BOT, address(0xF00D), false, token1.balanceOf(BOT) - bot1);
        assertEq(resumed.appliedFee, _lp(BASE + 25_000), "anchor recorded while paused still applies");
    }

    function test_Reversal_totalCappedAt75000() public {
        _setupOriginalPool();
        vm.prank(admin);
        hook.scheduleBaseFee(h13Key, 20_000); // highest base fee (2 %), applies after 6 h
        _advance(1, 6 hours);
        vm.prank(admin);
        hook.executeBaseFee(h13Key);
        uint256 bot1 = token1.balanceOf(BOT);
        _swap(BOT, BOT, true, OPEN_INPUT0);
        Leg memory close = _closeAll(BOT, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(68_181), "20,000 + 25,000 + 25,000 capped at F = 68,181");
    }

    // ------------------------------------------------------------------ fuzz: differential model

    // Reference model: tick before the first swap of each 12-second bucket, written
    // independently. Also every tick seen since (as a list), to take extremes by brute force.
    mapping(uint256 => bool) internal refHasAnchor;
    mapping(uint256 => int24) internal refAnchor;
    uint256 internal refTier1 = 300;
    uint256[] internal refSeenBlock;
    int24[] internal refSeenTick;

    function _refPenalty(int24 tick, bool zeroForOne) internal view returns (uint24) {
        uint256 maxDisp;
        uint256 nowB = ts / 12;
        uint256 from = nowB >= 5 ? nowB - 5 : 0;
        for (uint256 b = from; b <= nowB; ++b) {
            if (!refHasAnchor[b]) continue;
            int256 a = refAnchor[b];
            bool toward = zeroForOne ? int256(tick) > a : int256(tick) < a;
            if (!toward) continue;
            for (uint256 j; j < refSeenTick.length; ++j) {
                if (refSeenBlock[j] < b) continue;
                int256 d = zeroForOne ? int256(refSeenTick[j]) - a : a - int256(refSeenTick[j]);
                if (d > 0 && uint256(d) > maxDisp) maxDisp = uint256(d);
            }
        }
        if (maxDisp > 10_000) return 25_000;
        if (maxDisp >= refTier1) return 10_000;
        return 0;
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_Reversal_feeMatchesReferenceModel(uint256 seed) public {
        _setupOriginalPool();
        if (seed % 2 == 0) {
            refTier1 = 100 + (seed >> 128) % 901; // 100..1000
            _setThreshold(uint16(refTier1));
        }
        address[4] memory actors = [BOT, VICTIM, OTHER_ORIGIN, address(0xF00D)];
        _fund(OTHER_ORIGIN);
        _fund(address(0xF00D));
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (r % 3 == 0) {
                uint256 jump = (r >> 8) % 7; // 0..6 blocks
                _advance(jump, (r >> 16) % 90); // 0..89 s, crosses the 60-72 s window edge
            }
            address actor = actors[(r >> 24) % 4];
            bool zeroForOne = (r >> 32) % 2 == 0;
            uint256 amount = 1e12 + ((r >> 40) % 2 ether);

            int24 tick = _tick();
            if (!refHasAnchor[ts / 12]) {
                refHasAnchor[ts / 12] = true;
                refAnchor[ts / 12] = tick;
            }
            refSeenBlock.push(ts / 12);
            refSeenTick.push(tick);
            (uint24 previewed,,,,, uint24 quotedRev) = hook.quoteSwapFee(h13Key, actor, zeroForOne);
            previewed -= quotedRev; // F before the reversal surcharge (exact below the cap)
            uint256 expected = uint256(previewed) + _refPenalty(tick, zeroForOne);
            if (expected > 68_181) expected = 68_181;
            expected = _lp(expected);

            Leg memory leg = _swap(actor, actor, zeroForOne, amount);
            assertEq(leg.appliedFee, expected, "fee != reference model");
            assertLe(leg.appliedFee, 61_362, "cap: 0.9 x 68,181");
        }
    }

    // ------------------------------------------------------------------ per-pool threshold

    function _setThreshold(uint16 ticks) internal {
        vm.prank(admin);
        hook.scheduleReversalThreshold(h13Key, ticks);
        _advance(1, 6 hours);
        vm.prank(admin);
        hook.executeReversalThreshold(h13Key);
        assertEq(hook.getReversalTier1Ticks(h13Key), ticks);
    }

    function test_Reversal_thresholdBoundsAndDefault() public {
        _setupOriginalPool();
        assertEq(hook.getReversalTier1Ticks(h13Key), 300, "default");
        vm.startPrank(admin);
        vm.expectRevert("Threshold out of range");
        hook.scheduleReversalThreshold(h13Key, 99);
        vm.expectRevert("Threshold out of range");
        hook.scheduleReversalThreshold(h13Key, 1001);
        hook.scheduleReversalThreshold(h13Key, 100);
        hook.scheduleReversalThreshold(h13Key, 1000);
        vm.stopPrank();
    }

    function test_Reversal_thresholdOnlyAdmin() public {
        _setupOriginalPool();
        vm.expectRevert();
        vm.prank(BOT);
        hook.scheduleReversalThreshold(h13Key, 100);
        vm.prank(admin);
        hook.scheduleReversalThreshold(h13Key, 100);
        vm.expectRevert();
        vm.prank(BOT);
        hook.cancelReversalThreshold(h13Key);
        _advance(1, 6 hours);
        vm.expectRevert();
        vm.prank(BOT);
        hook.executeReversalThreshold(h13Key);
        assertEq(hook.getReversalTier1Ticks(h13Key), 300, "non-admin cannot apply");
    }

    function test_Reversal_thresholdDelayAndCancel() public {
        _setupOriginalPool();
        vm.prank(admin);
        hook.scheduleReversalThreshold(h13Key, 100);
        _advance(1, 6 hours - 1);
        vm.expectRevert("Delay not elapsed");
        vm.prank(admin);
        hook.executeReversalThreshold(h13Key);
        assertEq(hook.getReversalTier1Ticks(h13Key), 300, "unchanged before 6 h");
        vm.prank(admin);
        hook.cancelReversalThreshold(h13Key);
        _advance(1, 1);
        vm.expectRevert("Nothing pending");
        vm.prank(admin);
        hook.executeReversalThreshold(h13Key);
        assertEq(hook.getReversalTier1Ticks(h13Key), 300, "cancelled");
    }

    /// @notice Deep pool: a ~100-300 tick sandwich escapes at 300 but pays at 100.
    function test_Reversal_threshold100CatchesSmallerReversal() public {
        _setupPool(60, -6000, 6000);
        uint256 snap = vm.snapshotState();
        uint256 bot1 = token1.balanceOf(BOT);
        Leg memory open = _swap(BOT, BOT, true, 1 ether);
        uint256 displacement = uint256(-int256(open.tickAfter));
        emit log_named_uint("deep-pool displacement ticks", displacement);
        assertGe(displacement, 100);
        assertLt(displacement, 300);
        Leg memory closeDefault = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(closeDefault.appliedFee, _lp(BASE), "default 300: not penalized");

        vm.revertToState(snap);
        _setThreshold(100);
        _swap(BOT, BOT, true, 1 ether);
        Leg memory close100 = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close100.appliedFee, _lp(BASE + 10_000), "threshold 100: tier 1");
    }

    /// @notice Raising to 1,000 spares a 300-1,000 tick reversal; tier 2 is unchanged.
    function test_Reversal_threshold1000SparesMediumReversal() public {
        _setupPool(60, -6000, 6000);
        _setThreshold(1000);
        uint256 bot1 = token1.balanceOf(BOT);
        Leg memory open = _swap(BOT, BOT, true, 3 ether);
        uint256 displacement = uint256(-int256(open.tickAfter));
        emit log_named_uint("medium displacement ticks", displacement);
        assertGe(displacement, 300);
        assertLt(displacement, 1000);
        Leg memory close = _closeAll(OTHER_ORIGIN, token1.balanceOf(BOT) - bot1);
        assertEq(close.appliedFee, _lp(BASE), "threshold 1000: not penalized");
    }

    function test_Reversal_threshold1000KeepsTier2() public {
        _setupOriginalPool();
        _setThreshold(1000);
        (,,, Leg memory close) = _sandwich(OTHER_ORIGIN, 0, true);
        assertEq(close.appliedFee, _lp(BASE + 25_000), "tier 2 above 10,000 ticks unchanged");
    }

    // ------------------------------------------------------------------ gas

    /// @notice quoteSwapFee gives the full cost of a close, reversal surcharge included.
    function test_Reversal_quoteSwapFeeShowsFullCostOfClose() public {
        _setupOriginalPool();
        _swap(BOT, BOT, true, OPEN_INPUT0);
        _swap(VICTIM, VICTIM, true, VICTIM_INPUT0);

        (uint24 f, uint24 lp, uint256 hookPpm, uint256 total, uint24 cooldown, uint24 reversal) =
            hook.quoteSwapFee(h13Key, OTHER_ORIGIN, false);
        assertEq(cooldown, 0, "other origin has no cooldown");
        assertEq(reversal, 25_000, "tier-2 reversal");
        assertEq(f, BASE + 25_000, "F");
        assertEq(lp, _lp(BASE + 25_000), "LPs get 0.9F");
        assertEq(hookPpm, (BASE + 25_000) / 5, "hook gets F/5");
        assertEq(total, uint256(lp) + hookPpm, "total = LP + hook");

        // Same direction as the move: no reversal surcharge.
        (,,,,, uint24 sameDir) = hook.quoteSwapFee(h13Key, OTHER_ORIGIN, true);
        assertEq(sameDir, 0, "no surcharge moving away from anchor");
    }

    /// @notice Exact-output: quoted hook ppm applies to the real input (ERC-6909 claim).
    function test_Reversal_quoteSwapFeeMatchesExactOutputClaim() public {
        _setupOriginalPool();
        (, uint24 lp, uint256 hookPpm,,,) = hook.quoteSwapFee(h13Key, BOT, true);
        uint256 claimBefore = manager.balanceOf(address(hook), uint256(uint160(Currency.unwrap(currency0))));
        uint256 in0Before = token0.balanceOf(BOT);
        vm.recordLogs();
        vm.prank(BOT, BOT);
        swap(h13Key, true, int256(0.1 ether), ZERO_BYTES);
        assertEq(_appliedFee(), lp, "LP fee");
        uint256 claim = manager.balanceOf(address(hook), uint256(uint160(Currency.unwrap(currency0)))) - claimBefore;
        uint256 paid = in0Before - token0.balanceOf(BOT);
        assertEq(claim, (paid - claim) * hookPpm / 1e6, "hook claim = real input x quoted ppm");
    }

    function test_Reversal_gasFirstAndLaterSwapInBucket() public {
        _setupOriginalPool();
        _swap(VICTIM, VICTIM, true, 1e15); // warm pool state
        _advance(1, 12); // next bucket
        uint256 g0 = gasleft();
        vm.prank(BOT, BOT);
        swap(h13Key, true, -int256(1e15), ZERO_BYTES);
        uint256 first = g0 - gasleft();
        g0 = gasleft();
        vm.prank(VICTIM, VICTIM);
        swap(h13Key, false, -int256(1e15), ZERO_BYTES);
        uint256 later = g0 - gasleft();
        emit log_named_uint("gas, first swap in bucket (records anchor)", first);
        emit log_named_uint("gas, later swap in same bucket", later);
    }
}
