// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {RecentBase} from "./BVCCRecentActivity.t.sol";

/// @notice A snapshot holds the time-weighted average price
///         since the previous one, so a price held for a second cannot poison it. A move that
///         really holds is still priced, and the current spot is still compared at once.
contract BVCCTwapSnapshotTest is RecentBase {
    uint256 internal constant PUMP = 30 ether; // ~6 % price move, ~300 bps of sqrtPrice

    function setUp() public {
        _deploy();
    }

    function _spot() internal view returns (uint160 p) {
        (p,,,) = StateLibrary.getSlot0(IPoolManager(address(manager)), pid);
    }

    /// Swap until the price is exactly `target` (fresh origin, no cooldown).
    function _swapTo(uint160 target) internal {
        bool zeroForOne = _spot() > target;
        vm.prank(address(this), address(nextOrigin++));
        swapRouter.swap(
            pk,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(1000 ether), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        assertEq(_spot(), target, "price restored");
    }

    /// Snapshot 1 at t0; the pump is held from t0 + 900 - hold until the snapshot at t0 + 900,
    /// then the price goes back. Returns F ten minutes later.
    function _pumpHeld(uint256 hold) internal returns (uint24) {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 0.001 ether); // snapshot 1
        uint160 p0 = _spot();
        vm.warp(t0 + 900 - hold);
        vm.roll(block.number + 1);
        _swap(false, PUMP);
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swap(false, 1e12); // first swap at the boundary: snapshot 2
        _swapTo(p0);
        vm.warp(t0 + 900 + 10 minutes);
        vm.roll(block.number + 50);
        return _F();
    }

    /// The attack: price pumped one second before the snapshot and returned right after.
    /// The old snapshot stored the pumped spot and priced the pool at x4 for an hour.
    function test_Twap_oneSecondSpikeDoesNotPoisonSnapshot() public {
        uint24 f = _pumpHeld(1);
        assertEq(f, _expF(8_000), "calm: a 1 s spike moves the 15 min average by ~1/900");
    }

    /// Even a spike held for a minute stays under the first threshold (30 bps).
    function test_Twap_oneMinuteSpikeStaysCalm() public {
        assertEq(_pumpHeld(60), _expF(8_000));
    }

    /// Held for half the interval: the average is halfway (~150 bps away) -> x2.
    function test_Twap_halfIntervalHoldIsPartlyPriced() public {
        assertEq(_pumpHeld(450), _expF(20_000));
    }

    /// Held for the whole interval: the snapshot is the moved price -> x4 when it goes back.
    function test_Twap_moveHeldWholeIntervalIsPriced() public {
        assertEq(_pumpHeld(900), _expF(40_000));
    }

    /// A real move is priced at once: the spot is compared with averages taken before it.
    function test_Twap_realMovePricedImmediately() public {
        _swap(true, 0.001 ether);
        _advance(20 minutes);
        _swap(false, 1e12); // snapshot 2, average at the old price
        _swap(false, PUMP);
        assertEq(_F(), _expF(40_000), "x4 right after the move");
    }

    /// Several spikes, one at each boundary, still do not add up to a move.
    function test_Twap_repeatedSpikesStayCalm() public {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 0.001 ether);
        uint160 p0 = _spot();
        for (uint256 k = 1; k <= 3; ++k) {
            vm.warp(t0 + 900 * k - 1);
            vm.roll(block.number + 1);
            _swap(false, PUMP);
            vm.warp(t0 + 900 * k);
            vm.roll(block.number + 1);
            _swap(false, 1e12);
            _swapTo(p0);
        }
        vm.warp(t0 + 2700 + 10 minutes);
        assertEq(_F(), _expF(8_000), "three poisoned boundaries: still calm");
    }

    /// V-TWAP-1: a spike far outside the liquidity (almost free there) held one second before
    /// the snapshot. Unclamped, x100 sqrt for 1 s moved the 15 min average ~11 % -> x4.
    /// Each sample counts at most 25 % per 15 min from the last snapshot, so the average
    /// barely moves (x100 for 1 s counts as +25 % for 1 s: ~3 bps).
    function test_Twap_spikeOutsideLiquidityIsClamped() public {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 0.001 ether); // snapshot 1
        uint160 p0 = _spot();
        vm.warp(t0 + 899);
        vm.roll(block.number + 1);
        _swapTo(p0 * 100);
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swap(false, 1e12); // snapshot 2
        _swapTo(p0);
        vm.warp(t0 + 900 + 10 minutes);
        vm.roll(block.number + 50);
        assertEq(_F(), _expF(8_000), "x100 for 1 s: calm");
    }

    /// Same spike downwards.
    function test_Twap_dropOutsideLiquidityIsClamped() public {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 0.001 ether);
        uint160 p0 = _spot();
        vm.warp(t0 + 899);
        vm.roll(block.number + 1);
        _swapTo(p0 / 100);
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swap(false, 1e12);
        _swapTo(p0);
        vm.warp(t0 + 900 + 10 minutes);
        vm.roll(block.number + 50);
        assertEq(_F(), _expF(8_000), "/100 for 1 s: calm");
    }

    /// A spike held for a full 12 s block either way counts 25 % x 12/900 ~ 33 bps: just over
    /// the first threshold (30 bps), so the pool loses the calm discount (x1) for ~1 h. No more.
    function _blockSpike(uint256 num, uint256 den) internal returns (uint24) {
        uint256 t0 = vm.getBlockTimestamp();
        _swap(true, 0.001 ether);
        uint160 p0 = _spot();
        vm.warp(t0 + 888);
        vm.roll(block.number + 1);
        _swapTo(uint160((uint256(p0) * num) / den));
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swap(false, 1e12);
        _swapTo(p0);
        vm.warp(t0 + 900 + 10 minutes);
        vm.roll(block.number + 50);
        return _F();
    }

    function test_Twap_blockSpikeUpAtMostNormal() public {
        assertEq(_blockSpike(100, 1), _expF(10_000));
    }

    function test_Twap_blockSpikeDownAtMostNormal() public {
        assertEq(_blockSpike(1, 100), _expF(10_000));
    }

    /// A large real move (x4 price, x2 sqrt) that holds in an active pool: priced at once,
    /// and the snapshots follow it 25 % per interval, so the fee calms down within ~2 h.
    function test_Twap_bigRealMovePricedThenCatchesUp() public {
        _swap(true, 0.001 ether);
        _advance(20 minutes);
        _swap(false, 1e12); // snapshot 2 at the old price
        uint160 p1 = _spot() * 2;
        _swapTo(p1);
        assertEq(_F(), _expF(40_000), "x4 right after the move");
        uint256 calmAfter;
        for (uint256 k = 1; k <= 16; ++k) {
            _advance(15 minutes);
            _swap(false, 1e12);
            _swapTo(p1);
            if (calmAfter == 0 && _F() == _expF(8_000)) calmAfter = k;
        }
        // x4 at once, x2 from the 4th interval, calm from the 7th (unclamped: ~1 h).
        assertEq(calmAfter, 7, "calm after 7 intervals");
    }

    /// After a real x4 move in a quiet pool, the band grows with the time elapsed, so the first
    /// snapshot after a quiet day already holds the real price.
    function test_Twap_quietPoolCatchesUpInOneSnapshot() public {
        _swap(true, 0.001 ether);
        _advance(20 minutes);
        _swap(false, 1e12);
        uint160 p1 = _spot() * 2;
        _swapTo(p1); // real x4 move that holds
        _advance(1 days);
        assertEq(_F(), _expF(8_000), "old snapshots aged out: calm");
        _swap(false, 1e12); // first swap of the day: new snapshot
        _swapTo(p1);
        _advance(10 minutes);
        assertEq(_F(), _expF(8_000), "the next user also pays calm");
    }

    /// The accumulator never reverts: huge prices and long gaps.
    function testFuzz_Twap_extremePriceAndGapNeverRevert(uint256 gap, bool up) public {
        gap = bound(gap, 1, 400 days);
        _swap(true, 0.001 ether);
        _swapTo(up ? TickMath.MAX_SQRT_PRICE - 1 : TickMath.MIN_SQRT_PRICE + 1);
        vm.warp(vm.getBlockTimestamp() + gap);
        vm.roll(block.number + 1);
        _swapTo(up ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
        _F();
    }
}
