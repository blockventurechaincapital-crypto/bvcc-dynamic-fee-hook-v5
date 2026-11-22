// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {RecentBase} from "./BVCCRecentActivity.t.sol";

/// @notice TWAP sample band: each snapshot sample is clamped to ref x max(elapsed, 900) / 3600
///         around the last snapshot (25 % per 15 min). Short spikes are filtered, real moves are not.
contract BVCCTwapBandTest is RecentBase {
    function setUp() public {
        _deploy();
    }

    function _spot() internal view returns (uint160 p) {
        (p,,,) = StateLibrary.getSlot0(IPoolManager(address(manager)), pid);
    }

    function _go(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(block.number + 1);
    }

    function _swapTo(uint160 target) internal {
        bool zeroForOne = _spot() > target;
        vm.prank(address(this), address(nextOrigin++));
        swapRouter.swap(
            pk,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(5000 ether), sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        assertEq(_spot(), target, "target price");
    }

    /// Price at `tick` and 5 h of calm there.
    function _calmAt(int24 tick) internal {
        uint160 t = TickMath.getSqrtPriceAtTick(tick);
        if (_spot() != t) _swapTo(t);
        for (uint256 i; i < 20; ++i) {
            _go(900);
            _swap(i % 2 == 0, 0.001 ether);
        }
        assertEq(_F(), _expF(8_000), "calm");
    }

    /// Spike of `num/den` (sqrt) held `hold` s before the interval boundary, back at the boundary.
    /// Returns F 10 min later and the last snapshot's excess in bps.
    function _spikeAtBoundary(uint256 hold, uint256 num, uint256 den) internal returns (uint24 f, uint256 excessBps) {
        uint256 t0 = vm.getBlockTimestamp();
        uint160 p0 = _spot();
        vm.warp(t0 + 900 - hold);
        vm.roll(block.number + 1);
        _swapTo(uint160((uint256(p0) * num) / den));
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swapTo(p0); // first swap of the interval: snapshot + return
        (uint160 s,) = hook.priceHistory(pid, 3);
        uint256 d = s > p0 ? s - p0 : p0 - s;
        excessBps = (d * 10_000) / p0;
        _go(10 minutes);
        f = _F();
    }

    /// One mainnet block (12 s) of +160 % sqrt at the boundary weighs ref x 12 / 3600 (~33 bps):
    /// the pool loses the calm discount (x1) but does not reach x2.
    function test_TwapBand_upSpike12sBounded() public {
        _calmAt(5950);
        (uint24 f, uint256 ex) = _spikeAtBoundary(12, 26, 10);
        assertLe(ex, 34, "12 s weigh ref*12/3600");
        assertEq(f, _expF(10_000), "x1, not x2");
    }

    /// Same 12 s spike downwards at the lower edge of liquidity.
    function test_TwapBand_downSpike12sBounded() public {
        _calmAt(-5950);
        (uint24 f, uint256 ex) = _spikeAtBoundary(12, 10, 26);
        assertLe(ex, 34);
        assertEq(f, _expF(10_000));
    }

    /// A real +20 % sqrt move right after a snapshot, with swaps every 60 s at the new price:
    /// the band (>= 25 %) never clamps and the next snapshot is the moved price.
    /// Kills the mutant "band = ref x elapsed / 3600 without the 900 s minimum".
    function test_TwapBand_realMoveWithFrequentSwapsNotClamped() public {
        _calmAt(0);
        uint256 t0 = vm.getBlockTimestamp();
        uint160 p1 = uint160((uint256(_spot()) * 120) / 100);
        _swapTo(p1); // same second as the last snapshot
        for (uint256 k = 1; k < 15; ++k) {
            vm.warp(t0 + k * 60);
            vm.roll(block.number + 1);
            _swap(true, 1e9);
            _swapTo(p1);
        }
        vm.warp(t0 + 900);
        vm.roll(block.number + 1);
        _swap(true, 1e9); // snapshot
        (uint160 s,) = hook.priceHistory(pid, 3);
        assertApproxEqRel(uint256(s), uint256(p1), 1e14, "snapshot = moved price (+20 %)");
    }

    /// The band counts from the last snapshot, not from the last swap: snapshot at t0, +40 % sqrt
    /// jump at t0+890, next swap at t0+1790 (band ~ ref x 1790/3600 ~ 49.7 %). Expected average
    /// (890 x 1 + 900 x 1.4) / 1790 ~ 1.201. Kills the mutant "from the last swap" (25 % -> 1.126).
    function test_TwapBand_bandCountsFromLastSnapshot() public {
        _calmAt(0);
        uint256 t0 = vm.getBlockTimestamp();
        uint160 p0 = _spot();
        vm.warp(t0 + 890);
        vm.roll(block.number + 1);
        _swapTo(uint160((uint256(p0) * 140) / 100));
        vm.warp(t0 + 1790);
        vm.roll(block.number + 1);
        _swap(true, 1e9); // snapshot
        (uint160 s,) = hook.priceHistory(pid, 3);
        uint256 want = (uint256(p0) * 890 + ((uint256(p0) * 140) / 100) * 900) / 1790;
        assertApproxEqRel(uint256(s), want, 1e15, "average without clamping");
    }
}
