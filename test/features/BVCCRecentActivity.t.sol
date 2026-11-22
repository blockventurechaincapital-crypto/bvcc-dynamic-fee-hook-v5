// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

abstract contract RecentBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    uint256 constant H = 3600;
    BVCCDynamicFeeHook internal hook;
    PoolKey internal pk;
    PoolId internal pid;
    address internal admin = address(0xA11CE);
    uint160 internal nextOrigin = 0x10000;

    function _deploy() internal {
        vm.chainId(1);
        vm.warp(1_000_000);
        vm.roll(100);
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
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        _advance(6 minutes); // past the launch fee
    }

    function _advance(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(block.number + 1 + secs / 12);
    }

    /// Exact-input swap from a fresh origin (no cooldown).
    function _swap(bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        vm.prank(address(this), address(nextOrigin++));
        return swap(pk, zeroForOne, -int256(amountIn), ZERO_BYTES);
    }

    /// @dev F before the reversal surcharge (exact below the cap).
    function _F() internal view returns (uint24 f) {
        uint24 rev;
        (f,,,,, rev) = hook.quoteSwapFee(pk, address(0xFEE5), true);
        f -= rev;
    }

    function _vol()
        internal
        view
        returns (uint256 cur, uint256 past, uint256 last, uint8 hrs, uint256 prev)
    {
        (cur, past, last, hrs, prev) = hook.poolVolumes(pid);
    }

    /// Decreases at once; increases scaled by the closed hours (full strength from 6).
    function _ramp(uint256 full, uint256 hrs) internal pure returns (uint256) {
        if (hrs >= 6 || full <= 10_000) return full;
        return 10_000 + ((full - 10_000) * hrs) / 6;
    }

    function _tier(uint256 recent, uint256 avg) internal pure returns (uint256) {
        if (avg == 0) return recent == 0 ? 8_000 : 10_000;
        uint256 r = (recent * 10_000) / avg;
        return r < 5_000 ? 8_000 : r < 8_000 ? 9_000 : r < 15_000 ? 10_000 : r < 30_000 ? 12_000 : 14_000;
    }

    /// Independent reading of the stored volume state, walking hour by hour.
    function _modelVolumeMult() internal view returns (uint256) {
        (uint256 cur, uint256 past, uint256 last, uint8 hrs, uint256 prev) = _vol();
        if (last == 0) return 10_000;
        uint256 nowTs = vm.getBlockTimestamp();
        uint256 passed = (nowTs - last) / H;
        if (passed > 24) {
            past = 0;
            hrs = 0; // starts over like a new pool
            cur = 0;
            prev = 0;
        } else {
            for (uint256 h; h < passed; ++h) {
                prev = h == 0 ? cur : 0;
                past += cur;
                cur = 0;
                if (hrs < 24) hrs++;
                else past = (past * 23) / 24;
            }
        }
        if (passed > 0 && passed != 1) prev = 0;
        uint256 recent = cur + (prev * (H - (nowTs - (last + passed * H)))) / H;
        return _ramp(_tier(recent, hrs == 0 ? 0 : past / hrs), hrs);
    }

    /// F at the default base fee (2500 ppm) for a volatility multiplier, with the current volume multiplier.
    function _expF(uint256 volTier) internal view returns (uint24) {
        return uint24((uint256(2500) * ((volTier * _modelVolumeMult()) / 10_000)) / 10_000);
    }
}

/// @notice Volume: the multiplier compares the last 60 minutes with the 24 h average. Base 2 %,
///         tiny alternating swaps keep volatility at x0.8, so F = 16 000 x volume multiplier.
contract BVCCRecentVolumeTest is RecentBase {
    function setUp() public {
        _deploy();
        vm.prank(admin);
        hook.scheduleDefaultBaseFee(20_000);
        _advance(6 hours);
        vm.prank(admin);
        hook.executeDefaultBaseFee();
    }

    /// Seven quiet hours (0.001 per hour), then a busy stretch of 0.1 at the end of an hour.
    function _busyHour() internal returns (uint256 hourStart) {
        for (uint256 h; h < 7; ++h) {
            if (h > 0) _advance(H);
            _swap(h % 2 == 0, 0.001 ether);
        }
        (,, hourStart,,) = _vol();
        // Move to 5 minutes before this hour ends and trade 0.1.
        vm.warp(hourStart + H - 5 minutes);
        _swap(true, 0.05 ether);
        _swap(false, 0.05 ether);
    }

    function test_Recent_busyHourFadesOutGradually() public {
        uint256 hourStart = _busyHour();
        assertEq(_F(), 22_400, "busy now: x1.4");

        vm.warp(hourStart + H + 1 minutes);
        assertEq(_F(), 22_400, "1 minute into the next hour: still busy");
        vm.warp(hourStart + H + 30 minutes);
        assertEq(_F(), 22_400, "half of the busy hour still counts: still well above average");
        vm.warp(hourStart + H + 58 minutes);
        uint24 late = _F();
        assertLt(late, 22_400, "almost out of the window");
        vm.warp(hourStart + 2 * H + 1);
        assertEq(_F(), 12_800, "the busy hour left the window: x0.8");
        vm.warp(hourStart + 8 * H);
        assertEq(_F(), 12_800, "seven quiet hours: x0.8");
    }

    /// The fee never jumps up at an hour boundary when nothing happens.
    function test_Recent_noJumpAtHourBoundary() public {
        uint256 hourStart = _busyHour();
        uint24 prev = _F();
        for (uint256 t = hourStart + H - 4 minutes; t < hourStart + 3 * H; t += 1 minutes) {
            vm.warp(t);
            uint24 f = _F();
            assertLe(f, prev, "without new swaps the fee only goes down");
            prev = f;
        }
    }

    /// The quote equals what a real swap is charged, at random times after the busy hour.
    function testFuzz_Recent_quoteEqualsChargedAfterGap(uint256 gap) public {
        uint256 hourStart = _busyHour();
        gap = bound(gap, 0, 40 * H);
        vm.warp(hourStart + H - 5 minutes + gap);
        address o = address(0xBEEF);
        (uint24 quoted,,,,,) = hook.quoteSwapFee(pk, o, true);
        vm.recordLogs();
        vm.prank(address(this), o);
        swap(pk, true, -int256(0.001 ether), ZERO_BYTES);
        (,,,,,, uint24 charged) = _lastFeeCalculated();
        assertEq(quoted, charged);
    }

    function _lastFeeCalculated() internal returns (bytes32, address, uint24, uint24, uint24, uint256, uint24) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("FeeCalculated(bytes32,address,uint24,uint24,uint24,uint256,uint256,string,bool,string)");
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == sig) {
                (uint24 baseFee, uint24 finalFee,,,,,,) =
                    abi.decode(logs[i - 1].data, (uint24, uint24, uint24, uint256, uint256, string, bool, string));
                return (0, address(0), baseFee, 0, 0, 0, finalFee);
            }
        }
        revert("no FeeCalculated");
    }

    // ------------------------------------------------------------ reference model

    uint256 mCur;
    uint256 mPast;
    uint256 mLast;
    uint8 mHrs;
    uint256 mPrev;

    /// Naive model: one hour at a time, no bound on steps.
    function _mRoll() internal {
        if (mLast == 0) return;
        uint256 passed;
        while (vm.getBlockTimestamp() >= mLast + H) {
            mLast += H;
            passed++;
            mPrev = passed == 1 ? mCur : 0;
            mPast += mCur;
            mCur = 0;
            if (mHrs < 24) mHrs++;
            else mPast = (mPast * 23) / 24;
        }
        if (passed > 24) {
            mPast = 0;
            mHrs = 0; // starts over like a new pool
        }
    }

    function _mMultiplier() internal view returns (uint24) {
        if (mLast == 0) return 10_000; // no swap yet
        uint256 recent = mCur + (mPrev * (H - (vm.getBlockTimestamp() - mLast))) / H;
        return uint24(_ramp(_tier(recent, mHrs == 0 ? 0 : mPast / mHrs), mHrs));
    }

    function testFuzz_Recent_matchesReferenceModel(uint256 seed) public {
        for (uint256 i; i < 30; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 k = r % 10;
            _advance(k < 6 ? r % (2 * H) : k < 9 ? r % (30 * H) : r % (60 * H));
            _mRoll();
            // F = 20 000 x volatility (x1 before any snapshot, then x0.8: tiny moves) x volume.
            uint256 volTier = mLast == 0 ? 10_000 : 8_000;
            assertEq(_F(), uint24((20_000 * ((volTier * _mMultiplier()) / 10_000)) / 10_000), "fee vs model");
            uint256 amt = 1e12 + (r >> 128) % 1e16;
            BalanceDelta d = _swap(i % 2 == 0, amt);
            int128 a0 = d.amount0();
            uint256 vol0 = a0 < 0 ? uint256(uint128(-a0)) : uint256(uint128(a0));
            if (mLast == 0) mLast = vm.getBlockTimestamp();
            (uint256 cur, uint256 past, uint256 last, uint8 hrs, uint256 prev) = _vol();
            mCur = cur; // token0 amount as the hook counts it (incl. hook fee on token0 output)
            assertGe(cur, vol0);
            assertEq(past, mPast, "past");
            assertEq(last, mLast, "lastHour");
            assertEq(hrs, mHrs, "hours");
            assertEq(prev, mPrev, "previous hour");
        }
    }

    function _feeFor(uint256 mult) internal pure returns (uint24) {
        return uint24((20_000 * ((8_000 * mult) / 10_000)) / 10_000);
    }

    /// High volume: the multiplier reaches x1.4 step by step, one sixth per closed hour.
    function test_Recent_highVolumeRampsUpHourByHour() public {
        _swap(true, 0.001 ether);
        for (uint256 k = 1; k <= 7; ++k) {
            _advance(H);
            uint256 snap = vm.snapshotState();
            _swap(true, 0.1 ether); // far above the average
            uint256 want = k >= 6 ? 14_000 : 10_000 + (4_000 * k) / 6;
            assertEq(_F(), _feeFor(want), "one sixth per closed hour");
            assertTrue(vm.revertToState(snap));
            _swap(k % 2 == 0, 0.001 ether);
        }
    }

    /// No volume: the discount also builds up, one sixth per closed hour.
    /// A pool that goes quiet is cheap at once: decreases do not wait for the six hours.
    function test_Recent_quietPoolIsCheapAtOnce() public {
        _swap(true, 0.001 ether);
        _advance(H);
        for (uint256 k = 2; k <= 7; ++k) {
            _advance(H);
            assertEq(_F(), _feeFor(8_000), "x0.8 as soon as the last 60 min are quiet");
        }
    }

    /// The sixth hour closes with high recent volume and no new swap: the step is small.
    function test_Recent_sixthHourStepIsSmall() public {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 1e12);
        vm.warp(t0 + 6 hours - 2);
        _swap(false, 1e15);
        vm.warp(t0 + 6 hours - 1);
        uint256 before = _F();
        vm.warp(t0 + 6 hours);
        uint256 afterClose = _F();
        assertEq(afterClose, 22_400, "full strength");
        assertLe(afterClose * 100, before * 107, "at most about +7 % at the boundary");
    }

    function testFuzz_Recent_gapOver24HoursStartsOver(uint256 idleHours) public {
        idleHours = bound(idleHours, 25, 500);
        _swap(true, 1 ether);
        (,, uint256 last0,,) = _vol();
        _advance(idleHours * H);
        (,, uint256 viewed24h,,,,) = hook.getPoolStats(pk);
        assertEq(viewed24h, 0, "nothing in the last 24 h");
        assertEq(_F(), _feeFor(8_000), "idle pool: x0.8");
        _swap(true, 1_000);
        (uint256 cur, uint256 past, uint256 last, uint8 hrs, uint256 prev) = _vol();
        assertEq(hrs, 0, "starts over");
        assertEq(past, 0);
        assertEq(prev, 0);
        assertEq(cur, 1_000);
        assertEq(last, last0 + idleHours * H, "hour grid kept");
    }

    /// After a day with no swaps, a dust swap does not give x1.4 when its hour closes.
    function test_Recent_dustAfterIdleDayDoesNotJump() public {
        _swap(true, 1 ether);
        _advance(30 * H);
        _swap(true, 1_000); // attacker dust
        (,, uint256 last,,) = _vol();
        vm.warp(last + H + 5 minutes); // the dust hour has closed
        vm.roll(block.number + 1);
        uint256 f = _F();
        assertLe(f, _feeFor(10_000), "at most x1, never x1.4");
        for (uint256 m = 5; m < 60; m += 5) {
            vm.warp(last + H + m * 1 minutes);
            assertLe(_F(), _feeFor(10_000), "no jump during the hour");
        }
    }

    /// Exactly 24 h with no swap keeps the history (24 empty hours closed); only more resets.
    function test_Recent_exactly24hKeepsHistory() public {
        _swap(true, 1 ether);
        (,, uint256 last0,,) = _vol();
        vm.warp(last0 + 24 * H);
        vm.roll(block.number + 1);
        _swap(true, 1_000);
        (, uint256 past, uint256 last, uint8 hrs,) = _vol();
        assertEq(hrs, 24, "24 closed hours");
        assertGt(past, 0, "first hour still in the average");
        assertEq(last, last0 + 24 * H);
    }
}

/// @notice Volatility: a price move counts in full while its snapshot is up to 1 h old and fades
///         to 0 at 2 h. Default base 2500 ppm; the volume multiplier comes from an independent model.
contract BVCCRecentVolatilityTest is RecentBase {
    function setUp() public {
        _deploy();
    }

    /// Snapshot at price 1, then a ~6 % move in the same block.
    function _move() internal returns (uint256 t0) {
        t0 = vm.getBlockTimestamp(); // via-IR may re-read TIMESTAMP for a copy of block.timestamp
        _swap(true, 0.001 ether);
        _swap(false, 30 ether);
    }

    function test_Recent_moveFadesFromOneToTwoHours() public {
        uint256 t0 = _move();
        assertEq(_F(), _expF(40_000), "x4 right after the move");
        vm.warp(t0 + H);
        assertEq(_F(), _expF(40_000), "still x4 at 1 h");
        uint24 prev = _F();
        bool sawMiddle;
        for (uint256 t = t0 + H; t <= t0 + 2 * H; t += 2 minutes) {
            vm.warp(t);
            uint24 f = _F();
            assertLe(f, prev, "fades without going back up");
            if (f < _expF(40_000) && f > _expF(8_000)) sawMiddle = true;
            prev = f;
        }
        assertTrue(sawMiddle, "passes through x2 / x1 on the way down");
        vm.warp(t0 + 2 * H);
        assertEq(_F(), _expF(8_000), "calm at 2 h: x0.8");
        vm.warp(t0 + 7 * H);
        // Seven closed hours: the volume multiplier is active and the last 60 min are empty.
        assertEq(_F(), 1_600, "calm after 7 h: x0.8 volatility, x0.8 volume");
        vm.warp(t0 + 30 * H);
        assertEq(_F(), 1_600, "a day with no volume stays calm");
    }

    /// The Bob example: an old move, 7 h of calm, then Ana trades a little. Bob pays calm.
    function test_Recent_oldMoveForgottenAfterQuiet() public {
        for (uint256 i; i < 4; ++i) {
            _swap(false, 8 ether);
            _advance(15 minutes);
        }
        assertGt(_F(), 2_500, "the afternoon move is priced");
        _advance(7 hours);
        _swap(true, 0.01 ether); // Ana
        _advance(10 minutes);
        assertEq(_F(), 1_600, "Bob: only Ana's small move counts (x0.8), quiet volume (x0.8)");
    }

    /// A move made at high gas (no dynamic fee) is snapshotted and priced once gas is normal.
    function test_Recent_highGasMoveStillCounts() public {
        _swap(true, 0.001 ether);
        _advance(4 hours);
        vm.txGasPrice(100 gwei);
        _swap(false, 30 ether);
        vm.txGasPrice(1 gwei);
        assertEq(_F(), _expF(40_000), "x4: the move is recent");
    }

    /// Same for a move during emergency mode.
    function test_Recent_emergencyMoveStillCounts() public {
        _swap(true, 0.001 ether);
        _advance(4 hours);
        vm.prank(admin);
        hook.activateEmergencyMode(pk);
        _swap(false, 30 ether);
        vm.prank(admin);
        hook.deactivateEmergencyMode(pk);
        assertEq(_F(), _expF(40_000));
    }

    // ------------------------------------------------------------ dust cannot hide a move

    /// A dust swap 15 minutes after the move adds a snapshot at the moved price. The older
    /// snapshot still shows the move, so the next swap pays the same.
    function test_Recent_dustSwapDoesNotHideMove() public {
        _move();
        _advance(15 minutes);
        assertEq(_F(), 10_000, "x4 before the dust swap");
        _swap(false, 1e12);
        assertEq(_F(), 10_000, "x4 after the dust swap");
    }

    /// Dust every 15 minutes keeps the fee up until the snapshot before the move is replaced,
    /// which takes four more snapshots: one hour.
    function test_Recent_repeatedDustKeepsMoveForAnHour() public {
        _move();
        for (uint256 i; i < 3; ++i) {
            _advance(15 minutes);
            _swap(false, 1e12);
            assertEq(_F(), 10_000, "still x4");
        }
        _advance(15 minutes);
        assertEq(_F(), _expF(40_000), "still x4 at 1 h, before the fifth snapshot");
    }

    /// Up and back down: the newest and the oldest snapshot both show the old price, a snapshot
    /// in the middle shows the move.
    function test_Recent_moveSeenOnlyByMiddleSnapshotCounts() public {
        _swap(true, 0.001 ether); // snapshot 1 at ~1:1
        _swap(false, 30 ether); // price up ~6 %
        _advance(15 minutes);
        _swap(false, 1e12); // snapshot 2 at the high price
        _swap(true, 30 ether); // price back down
        _advance(15 minutes);
        _swap(false, 1e12); // snapshot 3 at the low price
        _advance(15 minutes);
        _swap(false, 1e12); // snapshot 4 at the low price
        assertEq(_F(), 10_000, "x4 from the middle snapshot");
    }

    // Reference model: its own copy of the snapshots, largest aged move wins. Each snapshot
    // after the first holds the time-weighted average price since the previous one, with each
    // sample clamped to 25 % of the last snapshot per 15 min elapsed.
    uint160[] mPrice;
    uint256[] mTime;
    uint256 mCum;
    uint256 mLastT;
    uint256 mSnapCum;

    function _sqrtPrice() internal view returns (uint160 p) {
        (p,,,) = StateLibrary.getSlot0(IPoolManager(address(manager)), pid);
    }

    /// Called right before each swap, as the hook does in beforeSwap.
    function _mTake() internal {
        uint256 n = mTime.length;
        uint256 nowTs = vm.getBlockTimestamp();
        uint256 spot = _sqrtPrice();
        uint256 sample = spot;
        if (n > 0) {
            // Samples count at most 25 % (sqrt) per 15 min away from the last snapshot.
            uint256 ref = mPrice[n - 1];
            uint256 el = nowTs - mTime[n - 1];
            uint256 band = (ref / 4) * (el < 900 ? 1 : el / 900);
            if (sample > ref + band) sample = ref + band;
            if (sample + band < ref) sample = ref - band;
        }
        if (mLastT != 0) mCum += sample * (nowTs - mLastT);
        mLastT = nowTs;
        if (n > 0 && nowTs - mTime[n - 1] < 900) return;
        uint160 snap = n == 0 ? uint160(spot) : uint160((mCum - mSnapCum) / (nowTs - mTime[n - 1]));
        mSnapCum = mCum;
        if (n == 4) {
            for (uint256 i; i < 3; ++i) {
                mPrice[i] = mPrice[i + 1];
                mTime[i] = mTime[i + 1];
            }
            mPrice[3] = snap;
            mTime[3] = nowTs;
        } else {
            mPrice.push(snap);
            mTime.push(nowTs);
        }
    }

    function _mFee() internal view returns (uint24) {
        if (mTime.length == 0) return _expF(10_000);
        uint256 cur = _sqrtPrice();
        uint256 worst;
        for (uint256 i; i < mTime.length; ++i) {
            uint256 age = vm.getBlockTimestamp() - mTime[i];
            if (age >= 2 * H) continue;
            uint256 old = mPrice[i];
            uint256 v = ((cur > old ? cur - old : old - cur) * 10_000) / old;
            if (age > H) v = (v * (2 * H - age)) / H;
            if (v > worst) worst = v;
        }
        return _expF(worst < 30 ? 8_000 : worst < 100 ? 10_000 : worst < 200 ? 20_000 : 40_000);
    }

    /// F follows the largest aged move, times the volume multiplier.
    function testFuzz_Recent_volatilityMatchesReferenceModel(uint256 seed) public {
        for (uint256 i; i < 7; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            _advance(120 + r % 40 minutes);
            assertEq(_F(), _mFee(), "fee vs model");
            _mTake();
            uint256 amt = (r >> 64) % 3 == 0 ? 1e12 : 1e15 + (r >> 128) % 10 ether;
            _swap(r & 1 == 0, amt);
            assertEq(_F(), _mFee(), "fee vs model after the swap");
        }
    }
}
