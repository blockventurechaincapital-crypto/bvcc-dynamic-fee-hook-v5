// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice Extended invariant handler.
///         Three pools: P0 ERC20/ERC20 default base (seeded at t0), P1 native ETH/ERC20 with
///         base 2 % (seeded at t0), P2 ERC20/ERC20 seeded lazily by the fuzzer (launch mid-run).
///         Five LP actors x five ranges x three pools, a JIT actor and three swap origins.
///         Every property violation increments a counter that the invariants require to be 0.
contract ExtendedHandler is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 internal constant CORE_SWAP = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    bytes32 internal constant PENALTY_EVT = keccak256("LiquidityPenaltyDonated(bytes32,bytes32,uint256,uint256)");
    bytes32 internal constant GUARD_SLOT = 0xbae6fc7dee56f73f3e34cc164d3a0a50dcc9096fe497b4e8152cab3e3a6b7b00;
    uint256 internal constant WINDOW = 30 minutes;
    uint160 internal constant MIN_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_LIMIT = TickMath.MAX_SQRT_PRICE - 1;
    uint256 internal constant NP = 3; // pools
    uint256 internal constant NA = 5; // LP actors (actor 0 = seed LP)
    uint256 internal constant NR = 5; // ranges

    IPoolManager public manager;
    BVCCDynamicFeeHook public hook;
    PoolSwapTest public swapRouter;
    PoolModifyLiquidityTestNoChecks public liqRouter;
    address public admin;
    PoolKey[3] public keys;
    address[3] public tokens; // token A, token B, native(0)

    address[NA] public lps;
    address[3] public swappers;
    address public jit;

    mapping(uint256 => mapping(uint256 => mapping(uint256 => uint128))) public liq; // pool, actor, range
    // JIT positions whose exit reverted: removed in the solvency check.
    struct Leftover {
        uint8 p;
        int24 lo;
        int24 hi;
        bytes32 salt;
        uint128 l;
    }

    Leftover[] internal leftovers;

    // Unpacked reference model of the reversal window (differential check of the packing).
    struct Entry {
        uint256 bucket; // block.timestamp / 12
        int24 anchor;
        int24 low;
        int24 high;
    }

    mapping(uint256 => Entry[]) internal model; // pool => entries, oldest first
    uint256 internal jitSalt;

    // Expected hook balances (hook fees only).
    mapping(address => uint256) public expectedHookBal; // ERC20 / native sent to the hook directly (none)
    mapping(address => uint256) public expectedHookClaims; // ERC-6909, all hook fees

    // ---------------- violations
    uint256 public quoteMismatch;
    uint256 public capViolation;
    uint256 public hookFeeMismatch;
    uint256 public hookBalanceMoved; // hook balance changed on a liquidity action
    uint256 public penaltyMismatch; // early-exit penalty differs from (fees + debt) x left / window
    uint256 public jitProfit; // same-block JIT kept part of its fees
    uint256 public lockedAfterWindow;
    uint256 public unexpectedExitRevert;
    uint256 public collectReverted;
    uint256 public gasNotMonotonic;
    uint256 public gasRuleMismatch;
    uint256 public emergencyMismatch;
    uint256 public reversalModelMismatch;
    uint256 public solvencyFailure;
    uint256 public dustTooLarge;
    uint256 public maxDust;
    /// Input paid by swappers per token; bounds the rounding dust Uniswap keeps (see _drainAll).
    mapping(address => uint256) public swapInVolume;
    uint256 public dustToken;
    bytes public lastError;

    // ---------------- coverage
    uint256 public swaps;
    uint256[3] public swapsPerPool;
    uint256 public launchSwaps;
    uint256 public launchExactOut;
    uint256 public launchSwapsP2;
    uint256 public highGasSwaps;
    uint256 public highGasCapped; // rule fee hit base + 2 %
    uint256 public emergencySwaps;
    uint256 public emergencyDuringLaunch;
    uint256 public cooldownSwaps;
    uint256 public reversalTier1;
    uint256 public reversalTier2;
    uint256 public maxFeeHits; // F reached MAX_FINAL_FEE
    uint256 public base2pctSwaps;
    uint256 public nativeSwaps;
    uint256 public exactOutSwaps;
    uint256 public adds;
    uint256 public exitsInWindowPenalised;
    uint256 public exitsInWindowReverted;
    uint256 public exitsAfterWindow;
    uint256 public collectsWithDebt;
    uint256 public jitRounds;
    uint256 public jitRoundsWithFees;
    uint256 public solvencyChecks;
    uint256 public gasChecks;
    uint256 public baseFeeChanges;
    uint256 public emergencyToggles;
    uint256 public claimWithdrawals;

    constructor(
        IPoolManager manager_,
        BVCCDynamicFeeHook hook_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTestNoChecks liqRouter_,
        PoolKey[3] memory keys_,
        address admin_
    ) {
        manager = manager_;
        hook = hook_;
        swapRouter = swapRouter_;
        liqRouter = liqRouter_;
        admin = admin_;
        for (uint256 i; i < 3; i++) keys[i] = keys_[i];
        tokens[0] = Currency.unwrap(keys_[0].currency0);
        tokens[1] = Currency.unwrap(keys_[0].currency1);
        tokens[2] = address(0);
        for (uint256 i; i < NA; i++) lps[i] = _fund(address(uint160(0xB000 + i)));
        for (uint256 i; i < 3; i++) swappers[i] = _fund(address(uint160(0xC000 + i)));
        jit = _fund(address(0xD000));
    }

    receive() external payable {}

    function _fund(address a) internal returns (address) {
        vm.deal(a, 1e30);
        for (uint256 t; t < 2; t++) {
            MockERC20(tokens[t]).mint(a, 1e30);
            vm.startPrank(a);
            MockERC20(tokens[t]).approve(address(swapRouter), type(uint256).max);
            MockERC20(tokens[t]).approve(address(liqRouter), type(uint256).max);
            vm.stopPrank();
        }
        return a;
    }

    // ------------------------------------------------------------------ helpers

    function _range(uint256 p, uint256 r) internal view returns (int24 lo, int24 hi) {
        int24 ts = keys[p].tickSpacing;
        if (r == 0) return (-600, 600);
        if (r == 1) return (-1200, 0);
        if (r == 2) return (0, 1200);
        if (r == 3) return (-6000, 6000);
        return (TickMath.minUsableTick(ts), TickMath.maxUsableTick(ts));
    }

    function _salt(uint256 a, uint256 r) internal pure returns (bytes32) {
        return bytes32((a << 8) | r);
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : MockERC20(token).balanceOf(who);
    }

    function _hookBalances() internal view returns (uint256[6] memory b) {
        for (uint256 t; t < 3; t++) {
            b[t] = _bal(tokens[t], address(hook));
            b[3 + t] = manager.balanceOf(address(hook), uint256(uint160(tokens[t])));
        }
    }

    function _checkHookUnchanged(uint256[6] memory before) internal {
        uint256[6] memory a = _hookBalances();
        for (uint256 i; i < 6; i++) {
            if (a[i] != before[i]) hookBalanceMoved++;
        }
    }

    function _guardPosition(PoolId pid, bytes32 posKey)
        internal
        view
        returns (uint64 lastAdded, uint256 debt0, uint256 debt1)
    {
        bytes32 inner = keccak256(abi.encode(PoolId.unwrap(pid), uint256(GUARD_SLOT) + 1));
        bytes32 slot = keccak256(abi.encode(posKey, inner));
        uint256 w0 = uint256(vm.load(address(hook), slot));
        lastAdded = uint64(w0);
        debt0 = uint128(w0 >> 64);
        debt1 = uint256(vm.load(address(hook), bytes32(uint256(slot) + 1)));
    }

    function _pendingFees(uint256 p, int24 lo, int24 hi, bytes32 salt)
        internal
        view
        returns (uint256 f0, uint256 f1)
    {
        PoolId pid = keys[p].toId();
        (uint128 l, uint256 last0, uint256 last1) =
            manager.getPositionInfo(pid, address(liqRouter), lo, hi, salt);
        (uint256 g0, uint256 g1) = manager.getFeeGrowthInside(pid, lo, hi);
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, l, 1 << 128);
            f1 = FullMath.mulDiv(g1 - last1, l, 1 << 128);
        }
    }

    function _value(uint256 p) internal pure returns (uint256) {
        return p == 1 ? 1e24 : 0;
    }

    /// Modify liquidity as `who`; records hook balances around it.
    function _modify(address who, uint256 p, int24 lo, int24 hi, int256 delta, bytes32 salt)
        internal
        returns (bool ok, bytes memory err)
    {
        uint256[6] memory before = _hookBalances();
        vm.prank(who, who);
        try liqRouter.modifyLiquidity{value: _value(p)}(
            keys[p], ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: delta, salt: salt}), ""
        ) {
            ok = true;
        } catch (bytes memory e) {
            err = e;
        }
        _checkHookUnchanged(before);
    }

    /// Removes `l` and checks the early-exit penalty against (fees + debt) x left / window.
    function _exit(address who, uint256 p, int24 lo, int24 hi, uint128 l, bytes32 salt)
        internal
        returns (bool ok, bool inWindow, uint256 fees0, uint256 fees1, uint256 pen0, uint256 pen1)
    {
        PoolId pid = keys[p].toId();
        bytes32 posKey = keccak256(abi.encodePacked(address(liqRouter), lo, hi, salt));
        (uint64 lastAdded, uint256 debt0, uint256 debt1) = _guardPosition(pid, posKey);
        (fees0, fees1) = _pendingFees(p, lo, hi, salt);
        uint256 elapsed = block.timestamp - lastAdded;
        inWindow = elapsed < WINDOW;
        uint256 exp0 = inWindow ? ((fees0 + debt0) * (WINDOW - elapsed)) / WINDOW : 0;
        uint256 exp1 = inWindow ? ((fees1 + debt1) * (WINDOW - elapsed)) / WINDOW : 0;

        vm.recordLogs();
        bytes memory err;
        (ok, err) = _modify(who, p, lo, hi, -int256(uint256(l)), salt);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            if (!inWindow) {
                lockedAfterWindow++;
                lastError = err;
            } else if (!_contains(err, "Early exit penalty exceeds withdrawal") && !_contains(err, "No LPs in range for penalty")) {
                // Inside the window only the two documented reasons may stop an exit.
                unexpectedExitRevert++;
                lastError = err;
            }
            return (ok, inWindow, fees0, fees1, 0, 0);
        }
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == PENALTY_EVT) {
                (pen0, pen1) = abi.decode(logs[i].data, (uint256, uint256));
            }
        }
        if (pen0 != exp0 || pen1 != exp1) {
            penaltyMismatch++;
            emit log_named_uint("pen0", pen0);
            emit log_named_uint("exp0", exp0);
            emit log_named_uint("pen1", pen1);
            emit log_named_uint("exp1", exp1);
        }
    }

    function _modelRecord(uint256 p, int24 t) internal {
        Entry[] storage es = model[p];
        uint256 n = es.length;
        if (n != 0 && es[n - 1].bucket == block.timestamp / 12) {
            if (t < es[n - 1].low) es[n - 1].low = t;
            else if (t > es[n - 1].high) es[n - 1].high = t;
            return;
        }
        es.push(Entry(block.timestamp / 12, t, t, t));
    }

    /// Reversal surcharge by the unpacked model, with `t` as the current tick.
    function _modelPenalty(uint256 p, int24 t, bool zeroForOne) internal view returns (uint24) {
        Entry[] storage es = model[p];
        int24 runLow = t;
        int24 runHigh = t;
        bool currentSeen;
        uint256 maxD;
        // The current bucket's entry is widened with t (as _rollWindow does).
        for (uint256 k = es.length; k > 0; k--) {
            Entry memory e = es[k - 1];
            if (block.timestamp / 12 - e.bucket >= 6) break;
            int24 anchor = e.anchor;
            if (e.low < runLow) runLow = e.low;
            if (e.high > runHigh) runHigh = e.high;
            if (e.bucket == block.timestamp / 12) currentSeen = true;
            uint256 d;
            if (zeroForOne && t > anchor) d = uint256(int256(runHigh) - int256(anchor));
            else if (!zeroForOne && t < anchor) d = uint256(int256(anchor) - int256(runLow));
            if (d > maxD) maxD = d;
        }
        currentSeen;
        uint256 tier1 = hook.getReversalTier1Ticks(keys[p]);
        if (maxD > 10_000) return 25_000;
        if (maxD >= tier1) return 10_000;
        return 0;
    }

    /// The PoolManager wraps hook reverts (WrappedError), so look for the reason inside.
    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i <= hay.length - needle.length; i++) {
            bool m = true;
            for (uint256 j; j < needle.length; j++) {
                if (hay[i + j] != needle[j]) {
                    m = false;
                    break;
                }
            }
            if (m) return true;
        }
        return false;
    }

    struct SwapOut {
        bool ok;
        bool launch;
        uint24 charged;
        uint24 lpQuote;
        uint256 hookQuote;
    }

    function _swap(uint256 p, address origin, bool zeroForOne, bool exactIn, uint256 amount)
        internal
        returns (SwapOut memory o)
    {
        PoolKey memory key = keys[p];
        PoolId pid = key.toId();
        uint24 fQuote;
        uint24 cd;
        uint24 rev;
        (fQuote, o.lpQuote, o.hookQuote,, cd, rev) = hook.quoteSwapFee(key, origin, zeroForOne);
        uint256 ls = hook.getLaunchStart(pid);
        o.launch = !hook.emergencyMode(pid) && ls != 0 && block.timestamp < ls + 5 minutes;

        _checkRule(p, fQuote, cd, rev, o);
        (, int24 preTick,,) = manager.getSlot0(pid);
        {
            (,, bool pAnti,) = _flags(pid);
            uint24 want = (pAnti || hook.emergencyMode(pid)) ? 0 : _modelPenalty(p, preTick, zeroForOne);
            if (want != rev) {
                reversalModelMismatch++;
                emit log_named_uint("model rev", want);
                emit log_named_uint("hook rev", rev);
            }
        }

        uint256[6] memory before = _hookBalances();
        vm.recordLogs();
        vm.prank(origin, origin);
        try swapRouter.swap{value: p == 1 ? 1e24 : 0}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactIn ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? MIN_LIMIT : MAX_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            o.ok = true;
            _modelRecord(p, preTick);
        } catch {
            _checkHookUnchanged(before);
            return o;
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        int128 a0;
        int128 a1;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(manager) || logs[i].topics[0] != CORE_SWAP) continue;
            (a0, a1,,,, o.charged) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
        }
        if (o.charged != o.lpQuote) quoteMismatch++;
        if (!o.launch && (o.lpQuote > 61_362 || uint256(o.lpQuote) + o.hookQuote > 75_000)) capViolation++;
        if (o.launch && (o.lpQuote > 800_000 || o.hookQuote != 0)) capViolation++;

        // Expected hook fee from the pool delta (before the hook delta).
        int128 outAmt = zeroForOne ? a1 : a0;
        int128 inAmt = zeroForOne ? a0 : a1;
        if (inAmt < 0) {
            swapInVolume[Currency.unwrap(zeroForOne ? key.currency0 : key.currency1)] += uint256(uint128(-inAmt));
        }
        uint256 expected;
        address feeToken;
        if (outAmt > 0) {
            uint256 basis = exactIn ? uint256(uint128(outAmt)) : uint256(uint128(-inAmt));
            expected = (basis * o.hookQuote) / 1_000_000;
            feeToken = Currency.unwrap(
                exactIn ? (zeroForOne ? key.currency1 : key.currency0) : (zeroForOne ? key.currency0 : key.currency1)
            );
        }
        uint256[6] memory a = _hookBalances();
        for (uint256 t; t < 3; t++) {
            // Both modes keep the hook fee as ERC-6909 claims; token balances never move.
            uint256 wantBal = before[t];
            uint256 wantClaim = before[3 + t] + (feeToken == tokens[t] ? expected : 0);
            if (a[t] != wantBal || a[3 + t] != wantClaim) hookFeeMismatch++;
        }
        if (expected > 0) expectedHookClaims[feeToken] += expected;
    }

    /// The single gas rule, emergency mode and the caps, from the quote.
    function _checkRule(uint256 p, uint24 fQuote, uint24 cd, uint24 rev, SwapOut memory o) internal {
        PoolId pid = keys[p].toId();
        uint24 base = hook.getPoolBaseFee(keys[p]);
        bool emerg = hook.emergencyMode(pid);
        (,,, bool pEmerg) = _flags(pid);
        uint256 g = tx.gasprice;
        uint256 mult = g <= 5 gwei ? 0 : g <= 10 gwei ? 56_000 : g <= 20 gwei ? 65_000 : 75_000;
        if (emerg) {
            uint256 h = base / 5 > 250 ? base / 5 : 250;
            if (fQuote != base || o.lpQuote != (uint256(base) * 9) / 10 || o.hookQuote != h) emergencyMismatch++;
            return;
        }
        if (mult != 0 && !pEmerg) {
            uint256 x = (uint256(base) * mult) / 10_000;
            uint256 cap = uint256(base) + 20_000;
            if (x > cap) x = cap;
            uint256 want = x + uint256(cd) + rev;
            if (want > 68_181) want = 68_181;
            if (fQuote != want) gasRuleMismatch++;
        }
        // Without surcharges, F never exceeds base + 2 %.
        if (uint256(fQuote) > uint256(base) + 20_000 + cd + rev) gasRuleMismatch++;
        if (fQuote == 68_181) maxFeeHits++;
    }

    function _flags(PoolId pid) internal view returns (bool enabled, bool pDyn, bool pAnti, bool pEmerg) {
        (enabled, pDyn, pAnti, pEmerg,,,,,,,,,,,,,,,,,) = hook.dynamicConfigs(pid);
    }

    function _amount(uint256 raw, uint256 seed) internal pure returns (uint256) {
        uint256 e = seed % 4; // 1e15 .. 1e21
        uint256 hi = [uint256(1e16), 1e18, 2e19, 3e20][e];
        return bound(raw, 1e9, hi);
    }

    // ------------------------------------------------------------------ actions

    function swap(uint256 seed, uint256 amount) external {
        uint256 p = seed % NP;
        bool zeroForOne = (seed >> 2) & 1 == 0;
        bool exactIn = (seed >> 3) & 1 == 0;
        uint256[4] memory gas = [uint256(1 gwei), 6 gwei, 15 gwei, 25 gwei];
        vm.txGasPrice(gas[(seed >> 4) % 4]);
        address origin = swappers[(seed >> 6) % 3];
        amount = _amount(amount, seed >> 8);
        if (!exactIn) amount = amount / 4 + 1;

        (uint24 f,,,, uint24 cd, uint24 rev) = hook.quoteSwapFee(keys[p], origin, zeroForOne);
        f;
        SwapOut memory o = _swap(p, origin, zeroForOne, exactIn, amount);
        if (o.ok) {
            swaps++;
            swapsPerPool[p]++;
            if (o.launch) {
                launchSwaps++;
                if (!exactIn) launchExactOut++;
                if (p == 2) launchSwapsP2++;
            }
            if (tx.gasprice > 5 gwei) {
                highGasSwaps++;
                uint24 base = hook.getPoolBaseFee(keys[p]);
                if (uint256(base) * 56_000 / 10_000 > uint256(base) + 20_000) highGasCapped++;
            }
            if (hook.emergencyMode(keys[p].toId())) {
                emergencySwaps++;
                uint256 ls = hook.getLaunchStart(keys[p].toId());
                if (ls != 0 && block.timestamp < ls + 5 minutes) emergencyDuringLaunch++;
            }
            if (cd > 0) cooldownSwaps++;
            if (rev == 10_000) reversalTier1++;
            if (rev == 25_000) reversalTier2++;
            if (hook.getPoolBaseFee(keys[p]) == 20_000) base2pctSwaps++;
            if (p == 1) nativeSwaps++;
            if (!exactIn) exactOutSwaps++;
        }
        vm.txGasPrice(0);
    }

    function addLiquidity(uint256 seed, uint256 amount) external {
        uint256 p = seed % NP;
        uint256 a = 1 + ((seed >> 2) % (NA - 1));
        uint256 r = (seed >> 5) % NR;
        (int24 lo, int24 hi) = _range(p, r);
        uint128 l = uint128(bound(amount, 1e15, 500 ether));
        (bool ok,) = _modify(lps[a], p, lo, hi, int256(uint256(l)), _salt(a, r));
        if (ok) {
            liq[p][a][r] += l;
            adds++;
        }
    }

    /// Full or partial exit of a fuzzer position; checks the penalty formula.
    function exit(uint256 seed, uint256 frac) external {
        uint256 p = seed % NP;
        uint256 a = 1 + ((seed >> 2) % (NA - 1));
        uint256 r = (seed >> 5) % NR;
        uint128 have = liq[p][a][r];
        if (have == 0) return;
        uint128 l = (seed >> 8) & 1 == 0 ? have : uint128(bound(frac, 1, have));
        (int24 lo, int24 hi) = _range(p, r);
        (bool ok, bool inWindow,,, uint256 pen0, uint256 pen1) = _exit(lps[a], p, lo, hi, l, _salt(a, r));
        if (ok) {
            liq[p][a][r] = have - l;
            if (inWindow && (pen0 | pen1) != 0) exitsInWindowPenalised++;
            if (!inWindow) exitsAfterWindow++;
        } else if (inWindow) {
            exitsInWindowReverted++;
        }
    }

    function collect(uint256 seed) external {
        uint256 p = seed % NP;
        uint256 a = 1 + ((seed >> 2) % (NA - 1));
        uint256 r = (seed >> 5) % NR;
        if (liq[p][a][r] == 0) return;
        (int24 lo, int24 hi) = _range(p, r);
        (bool ok, bytes memory err) = _modify(lps[a], p, lo, hi, 0, _salt(a, r));
        if (!ok) {
            collectReverted++;
            lastError = err;
            return;
        }
        PoolId pid = keys[p].toId();
        (, uint256 d0, uint256 d1) =
            _guardPosition(pid, keccak256(abi.encodePacked(address(liqRouter), lo, hi, _salt(a, r))));
        if ((d0 | d1) != 0) collectsWithDebt++;
    }

    /// Same-block JIT: fresh position, victim swap, exit. Fees kept must be 0.
    function jitRound(uint256 seed, uint256 lAmt, uint256 swapAmt) external {
        uint256 p = seed % NP;
        PoolKey memory key = keys[p];
        if (manager.getLiquidity(key.toId()) == 0) return;
        (, int24 tick,,) = manager.getSlot0(key.toId());
        int24 ts = key.tickSpacing;
        int24 minW = (200 + ts - 1) / ts;
        int24 w = int24(int256(bound(seed >> 4, uint256(int256(minW)), uint256(int256(minW)) + 30))) * ts;
        int24 lo = (tick / ts) * ts - w;
        int24 hi = (tick / ts) * ts + w;
        if (lo < TickMath.minUsableTick(ts) || hi > TickMath.maxUsableTick(ts)) return;
        uint128 l = uint128(bound(lAmt, 1 ether, 2_000 ether));
        bytes32 salt = bytes32(uint256(0x1717_0000) + (++jitSalt));
        (bool ok,) = _modify(jit, p, lo, hi, int256(uint256(l)), salt);
        if (!ok) return;
        vm.txGasPrice(0);
        _swap(p, swappers[(seed >> 2) % 3], (seed >> 3) & 1 == 0, true, _amount(swapAmt, seed >> 12));
        (bool exitOk,, uint256 f0, uint256 f1, uint256 pen0, uint256 pen1) = _exit(jit, p, lo, hi, l, salt);
        jitRounds++;
        if ((f0 | f1) != 0) jitRoundsWithFees++;
        if (exitOk) {
            if (pen0 < f0 || pen1 < f1) jitProfit++;
        } else {
            leftovers.push(Leftover(uint8(p), lo, hi, salt, l));
        }
    }

    function warp(uint256 seed, uint256 secs) external {
        uint256 mode = seed % 4;
        if (mode == 0) secs = bound(secs, 1, 15);
        else if (mode == 1) secs = bound(secs, 1, 10 minutes);
        else if (mode == 2) secs = bound(secs, 10 minutes, 2 hours);
        else secs = bound(secs, 2 hours, 7 hours);
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + (mode == 0 ? 1 : bound(seed >> 4, 1, 50)));
    }

    function adminAction(uint256 seed, uint256 value) external {
        uint256 p = seed % NP;
        PoolKey memory key = keys[p];
        PoolId pid = key.toId();
        uint256 action = (seed >> 2) % 9;
        vm.startPrank(admin);
        if (action == 0) {
            uint24 v = (value & 1) == 0 ? 20_000 : uint24(bound(value, 100, 20_000));
            try hook.scheduleBaseFee(key, v) {} catch {}
        } else if (action == 1) {
            try hook.executeBaseFee(key) {
                baseFeeChanges++;
            } catch {}
        } else if (action == 2) {
            if (hook.emergencyMode(pid)) hook.deactivateEmergencyMode(key);
            else hook.activateEmergencyMode(key);
            emergencyToggles++;
        } else if (action == 3) {
            (, bool v,,) = _flags(pid);
            if (v) hook.unpauseDynamicFees(key);
            else hook.pauseDynamicFees(key);
        } else if (action == 4) {
            (,, bool v,) = _flags(pid);
            if (v) hook.unpauseAntiBot(key);
            else hook.pauseAntiBot(key);
        } else if (action == 5) {
            (,,, bool v) = _flags(pid);
            if (v) hook.unpauseEmergencyFees(key);
            else hook.pauseEmergencyFees(key);
        } else if (action == 6) {
            try hook.scheduleReversalThreshold(key, uint16(bound(value, 100, 1_000))) {} catch {}
        } else if (action == 7) {
            try hook.executeReversalThreshold(key) {} catch {}
        } else {
            // Withdraw part of the exact-output claims and exact-input balances.
            address t = tokens[value % 3];
            uint256 c = hook.accruedInputClaimFees(t);
            if (c > 0) {
                uint256 amt = bound(value >> 8, 1, c);
                hook.withdrawInputClaimFees(t, address(0xFEE), amt);
                expectedHookClaims[t] -= amt;
                claimWithdrawals++;
            }
            uint256 b = _bal(t, address(hook));
            if (b > 0) {
                uint256 amt = bound(value >> 16, 1, b);
                if (t == address(0)) hook.withdrawNative(address(0xFEE), amt);
                else hook.withdrawHookFees(t, address(0xFEE), amt);
                expectedHookBal[t] -= amt;
            }
        }
        vm.stopPrank();
    }

    /// Same state, more gas: the quoted cost never falls.
    function checkGasMonotonic(uint256 seed) external {
        uint256 p = seed % NP;
        address origin = swappers[(seed >> 2) % 3];
        bool zeroForOne = (seed >> 4) & 1 == 0;
        uint256[6] memory gas = [uint256(1 gwei), 5 gwei, 5 gwei + 1, 10 gwei + 1, 20 gwei + 1, 500 gwei];
        uint256 prevTotal;
        uint256 prevLp;
        for (uint256 i; i < gas.length; i++) {
            vm.txGasPrice(gas[i]);
            (, uint24 lp,, uint256 total,,) = hook.quoteSwapFee(keys[p], origin, zeroForOne);
            if (total < prevTotal || lp < prevLp) gasNotMonotonic++;
            prevTotal = total;
            prevLp = lp;
        }
        vm.txGasPrice(0);
        gasChecks++;
    }

    struct SolvencyResult {
        uint256 failures;
        uint256 dust;
        uint256 dustToken;
        bool tooLarge;
        bytes err;
    }

    /// After the window, every position (seed, fuzzer, JIT leftovers) leaves and the hook
    /// redeems all its claims; the PoolManager is left with dust only. Called once at the end
    /// of each run (afterInvariant): vm.snapshotState/revertToState inside a handler gave
    /// non-deterministic state in forge 1.x invariant replays, so the drain is terminal.
    function drainAndCheck() external {
        SolvencyResult memory s = _drainAll();
        solvencyChecks++;
        if (s.failures != 0) {
            solvencyFailure += s.failures;
            lastError = s.err;
        }
        if (s.dust > maxDust) (maxDust, dustToken) = (s.dust, s.dustToken);
        if (s.tooLarge) dustTooLarge++;
    }

    function _drainAll() internal returns (SolvencyResult memory s) {
        vm.warp(block.timestamp + WINDOW + 1);
        vm.roll(block.number + 1);
        for (uint256 p; p < NP; p++) {
            for (uint256 a; a < NA; a++) {
                for (uint256 r; r < NR; r++) {
                    uint128 l = liq[p][a][r];
                    if (l == 0) continue;
                    (int24 lo, int24 hi) = _range(p, r);
                    (bool ok, bytes memory err) = _modify(lps[a], p, lo, hi, -int256(uint256(l)), _salt(a, r));
                    if (!ok) {
                        s.failures++;
                        s.err = err;
                    }
                }
            }
        }
        for (uint256 i; i < leftovers.length; i++) {
            Leftover memory lf = leftovers[i];
            (bool ok, bytes memory err) = _modify(jit, lf.p, lf.lo, lf.hi, -int256(uint256(lf.l)), lf.salt);
            if (!ok) {
                s.failures++;
                s.err = err;
            }
        }
        vm.startPrank(admin);
        for (uint256 t; t < 3; t++) {
            uint256 c = hook.accruedInputClaimFees(tokens[t]);
            if (c > 0) {
                try hook.withdrawInputClaimFees(tokens[t], address(0xFEE), c) {}
                catch (bytes memory err) {
                    s.failures++;
                    s.err = err;
                }
            }
        }
        vm.stopPrank();
        for (uint256 t; t < 3; t++) {
            uint256 d = _bal(tokens[t], address(manager));
            if (d > s.dust) (s.dust, s.dustToken) = (d, t);
            // Uniswap rounds swap steps in the pool's favour. With a near-empty range (a few wei
            // of liquidity) pushed to an extreme price, that rounding alone leaves ~1e7 wei per
            // 5e18 swapped, with or without a hook. Allow 1e6 wei plus 1 ppb of the swap input;
            // a hook leak (fees are >= 100 ppm) is still far above this bound.
            if (d > 1e6 + swapInVolume[tokens[t]] / 1e9) s.tooLarge = true;
        }
    }

    // views for the invariants
    function seedPositions(uint256 p, uint128 l) external {
        // actor 0 seeds ranges 3 (±6000) and 4 (full range)
        for (uint256 r = 3; r < 5; r++) {
            (int24 lo, int24 hi) = _range(p, r);
            uint128 amt = r == 3 ? l : l / 10;
            (bool ok,) = _modify(lps[0], p, lo, hi, int256(uint256(amt)), _salt(0, r));
            require(ok, "seed failed");
            liq[p][0][r] += amt;
        }
    }

    function leftoverCount() external view returns (uint256) {
        return leftovers.length;
    }
}

/// Coverage columns: swaps;swaps P0;swaps P1 (ETH, 2%);swaps P2 (lazy);launch swaps;launch exact-out;launch swaps P2;high gas swaps;high gas capped base+2%;emergency swaps;emergency during launch;cooldown swaps;reversal tier1;reversal tier2;F at MAX_FINAL_FEE;base 2% swaps;native swaps;exact-out swaps;adds;exits in window penalised;exits in window reverted;exits after window;collects with debt;jit rounds;jit rounds with fees;jit leftovers;solvency checks;max dust;gas checks;base fee changes;emergency toggles;claim withdrawals
contract BVCCInvariantsExtendedTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    BVCCDynamicFeeHook internal hook;
    ExtendedHandler internal handler;
    PoolKey[3] internal pks;
    address internal admin = address(0xA11CE);

    function setUp() public {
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
        // The test chain is not in the built-in list: give it the generic gas tiers.
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        (pks[0],) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        (pks[1],) = initPool(
            CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1
        );
        (pks[2],) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, SQRT_PRICE_1_1);

        // P1: base fee 2 % before liquidity arrives.
        vm.prank(admin);
        hook.scheduleBaseFee(pks[1], 20_000);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(admin);
        hook.executeBaseFee(pks[1]);
        assertEq(hook.getPoolBaseFee(pks[1]), 20_000);

        handler = new ExtendedHandler(manager, hook, swapRouter, modifyLiquidityNoChecks, pks, admin);
        // Seeds start the launch of P0 and P1 now; P2 launches when the fuzzer first adds.
        handler.seedPositions(0, 100 ether);
        handler.seedPositions(1, 100 ether);

        // forge credits (gas limit - gas used) x tx.gasprice to the fuzzed sender of each call;
        // with a non-zero gas price and the hook or PoolManager as sender this adds ~1.07 ETH
        // to them (harness artefact found while building this suite). Keep the outer gas price
        // at 0 and never use protocol contracts as senders.
        vm.txGasPrice(0);
        excludeSender(address(hook));
        excludeSender(address(manager));
        excludeSender(address(handler));
        excludeSender(address(swapRouter));
        excludeSender(address(modifyLiquidityNoChecks));
        excludeSender(address(modifyLiquidityRouter));
        excludeSender(Currency.unwrap(currency0));
        excludeSender(Currency.unwrap(currency1));
        bytes4[] memory sel = new bytes4[](10);
        sel[0] = ExtendedHandler.swap.selector;
        sel[1] = ExtendedHandler.swap.selector;
        sel[2] = ExtendedHandler.swap.selector;
        sel[3] = ExtendedHandler.addLiquidity.selector;
        sel[4] = ExtendedHandler.exit.selector;
        sel[5] = ExtendedHandler.collect.selector;
        sel[6] = ExtendedHandler.jitRound.selector;
        sel[7] = ExtendedHandler.warp.selector;
        sel[8] = ExtendedHandler.adminAction.selector;
        sel[9] = ExtendedHandler.checkGasMonotonic.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: sel}));
    }

    /// Replay of a fuzzer sequence: a full-range position cut down to 2 wei of liquidity, then a
    /// 4.8e18 swap that pushes the price to the far end. Uniswap's own rounding keeps ~5e6 wei in
    /// the PoolManager; a pool with no hook keeps even more in the same sequence.
    function test_nearEmptyRangeDustIsUniswapRounding() public {
        handler.addLiquidity(376824645486098457752, 1221);
        handler.exit(3405341920730130736064459, type(uint256).max - 2);
        assertEq(manager.getLiquidity(pks[2].toId()), 2);
        handler.swap(408614576, 8703406642803894480404359616294593);
        handler.drainAndCheck();
        assertEq(handler.solvencyFailure(), 0);
        assertEq(handler.dustTooLarge(), 0);
        uint256 hookDust = handler.maxDust();
        assertGt(hookDust, 1e6, "above the old absolute bound");

        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        uint256 pm0 = t0.balanceOf(address(manager));
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(0)), 3000, 10, SQRT_PRICE_1_1);
        int24 lo = TickMath.minUsableTick(10);
        int24 hi = TickMath.maxUsableTick(10);
        modifyLiquidityNoChecks.modifyLiquidity(k, ModifyLiquidityParams(lo, hi, 1e15, 0), "");
        modifyLiquidityNoChecks.modifyLiquidity(k, ModifyLiquidityParams(lo, hi, -(1e15 - 2), 0), "");
        swap(k, true, -int256(4812131142284132640), ZERO_BYTES);
        modifyLiquidityNoChecks.modifyLiquidity(k, ModifyLiquidityParams(lo, hi, -2, 0), "");
        assertGt(t0.balanceOf(address(manager)) - pm0, hookDust, "no-hook pool keeps more dust");
    }

    /// Smoke test: every action runs without reverting from a fresh state.
    function test_smokeActions() public {
        handler.swap(0, 1 ether);
        handler.swap(5, 1 ether);
        handler.swap(1 | (1 << 3), 1 ether);
        handler.addLiquidity(2, 10 ether);
        handler.exit(2, 0);
        handler.addLiquidity(0, 10 ether);
        handler.collect(0);
        handler.jitRound(0, 100 ether, 10 ether);
        handler.warp(0, 5);
        handler.adminAction(2 << 2, 0);
        handler.checkGasMonotonic(0);
        handler.adminAction(8 << 2, 0);
        handler.drainAndCheck();
        assertEq(handler.solvencyFailure(), 0);
        assertEq(handler.dustTooLarge(), 0);
    }

    /// All properties in one invariant so each run is one campaign (forge runs one campaign
    /// per invariant function).
    function invariant_all() public view {
        assertEq(handler.quoteMismatch(), 0, "quote != charged LP fee");
        assertEq(handler.capViolation(), 0, "fee cap");
        assertEq(handler.hookFeeMismatch(), 0, "hook fee != hookPpm x basis");
        assertEq(handler.hookBalanceMoved(), 0, "hook balance moved on a liquidity action");
        assertEq(handler.penaltyMismatch(), 0, "penalty != (fees + debt) x left / window");
        assertEq(handler.jitProfit(), 0, "same-block JIT kept fees");
        assertEq(handler.lockedAfterWindow(), 0, "exit reverted after the window");
        assertEq(handler.unexpectedExitRevert(), 0, "exit in window reverted for an undocumented reason");
        assertEq(handler.collectReverted(), 0, "collect reverted");
        assertEq(handler.gasNotMonotonic(), 0, "more gas, lower fee");
        assertEq(handler.gasRuleMismatch(), 0, "single gas rule");
        assertEq(handler.emergencyMismatch(), 0, "emergency != base + hook");
        assertEq(handler.reversalModelMismatch(), 0, "reversal window differs from the unpacked model");
        assertEq(handler.solvencyFailure(), 0, "drain failed");
        assertEq(
            handler.dustTooLarge(),
            0,
            string.concat("dust ", vm.toString(handler.maxDust()), " token ", vm.toString(handler.dustToken()))
        );
        // Hook holdings are exactly the hook fees not yet withdrawn: it never keeps LP fees.
        for (uint256 t; t < 3; t++) {
            address tok = handler.tokens(t);
            uint256 bal = tok == address(0) ? address(hook).balance : MockERC20(tok).balanceOf(address(hook));
            assertEq(bal, handler.expectedHookBal(tok), "hook balance");
            assertEq(manager.balanceOf(address(hook), uint256(uint160(tok))), handler.expectedHookClaims(tok), "claims");
            assertEq(hook.accruedInputClaimFees(tok), handler.expectedHookClaims(tok), "accrued");
        }
        for (uint256 i; i < 3; i++) {
            uint24 base = hook.getPoolBaseFee(pks[i]);
            assertGe(base, 100);
            assertLe(base, 20_000);
        }
    }

    /// Per-run coverage, appended to .forge-snapshots/invariant-coverage.csv.
    function afterInvariant() public {
        handler.drainAndCheck();
        assertEq(handler.solvencyFailure(), 0, "drain failed");
        assertEq(
            handler.dustTooLarge(),
            0,
            string.concat("dust ", vm.toString(handler.maxDust()), " token ", vm.toString(handler.dustToken()))
        );
        string memory row = "";
        row = string.concat(row, vm.toString(handler.swaps()), ",");
        row = string.concat(row, vm.toString(handler.swapsPerPool(0)), ",");
        row = string.concat(row, vm.toString(handler.swapsPerPool(1)), ",");
        row = string.concat(row, vm.toString(handler.swapsPerPool(2)), ",");
        row = string.concat(row, vm.toString(handler.launchSwaps()), ",");
        row = string.concat(row, vm.toString(handler.launchExactOut()), ",");
        row = string.concat(row, vm.toString(handler.launchSwapsP2()), ",");
        row = string.concat(row, vm.toString(handler.highGasSwaps()), ",");
        row = string.concat(row, vm.toString(handler.highGasCapped()), ",");
        row = string.concat(row, vm.toString(handler.emergencySwaps()), ",");
        row = string.concat(row, vm.toString(handler.emergencyDuringLaunch()), ",");
        row = string.concat(row, vm.toString(handler.cooldownSwaps()), ",");
        row = string.concat(row, vm.toString(handler.reversalTier1()), ",");
        row = string.concat(row, vm.toString(handler.reversalTier2()), ",");
        row = string.concat(row, vm.toString(handler.maxFeeHits()), ",");
        row = string.concat(row, vm.toString(handler.base2pctSwaps()), ",");
        row = string.concat(row, vm.toString(handler.nativeSwaps()), ",");
        row = string.concat(row, vm.toString(handler.exactOutSwaps()), ",");
        row = string.concat(row, vm.toString(handler.adds()), ",");
        row = string.concat(row, vm.toString(handler.exitsInWindowPenalised()), ",");
        row = string.concat(row, vm.toString(handler.exitsInWindowReverted()), ",");
        row = string.concat(row, vm.toString(handler.exitsAfterWindow()), ",");
        row = string.concat(row, vm.toString(handler.collectsWithDebt()), ",");
        row = string.concat(row, vm.toString(handler.jitRounds()), ",");
        row = string.concat(row, vm.toString(handler.jitRoundsWithFees()), ",");
        row = string.concat(row, vm.toString(handler.leftoverCount()), ",");
        row = string.concat(row, vm.toString(handler.solvencyChecks()), ",");
        row = string.concat(row, vm.toString(handler.maxDust()), ",");
        row = string.concat(row, vm.toString(handler.gasChecks()), ",");
        row = string.concat(row, vm.toString(handler.baseFeeChanges()), ",");
        row = string.concat(row, vm.toString(handler.emergencyToggles()), ",");
        row = string.concat(row, vm.toString(handler.claimWithdrawals()), ",");
        vm.createDir(".forge-snapshots", true); // fresh clones do not have it
        vm.writeLine(".forge-snapshots/invariant-coverage.csv", row);
    }
}

