// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice Liquidity rules for the BVCC hook: minimum range width and anti-JIT window.
/// @dev Deployed library. The hook forwards the PoolManager callbacks unchanged through
///      DELEGATECALL (see BVCCDynamicFeeHook._forwardTo), so this code runs in the hook's
///      context: storage, ERC-6909 claims and PoolManager calls belong to the hook, and
///      msg.sender is the PoolManager (the hook checks it before forwarding). It keeps the hook
///      under the contract size limit.
///
///      Anti-JIT. Each position (owner, tickLower, tickUpper, salt) has a 30 min window that
///      restarts on every add. Fees are never held back: an add or a collect (zero-liquidity
///      remove) inside the window pays them out and records them as the position's debt. A
///      removal inside the window pays a penalty of (current fees + debt) x time left / window,
///      taken from the withdrawn principal and donated to the LPs in range: 100 % at the moment
///      of the last add, 0 % at the end of the window. After the window the debt is dropped.
///      PositionManager checks slippage on principal = payout - fees, so collects and adds are
///      untouched and only removals carry the penalty.
///      Limit: a removal whose principal in a token is below the penalty in that token (too
///      small, or an out-of-range position) reverts until the window ends.
///
///      Launch fee (anti-sniper). Starts automatically with the first liquidity added to the
///      pool. For 5 minutes the LP fee starts at 80 % and falls linearly to the normal total
///      fee (LP + hook); it all goes to LPs (no hook fee). It targets sniper bots that buy with no slippage limit; a
///      swap with a normal slippage limit reverts instead of paying it. Limit: if someone else
///      seeds the pool first, the window is spent before the real liquidity arrives, so projects
///      should create the pool and add liquidity in one transaction.
///      Note for projects: launch fees are large, and so is the anti-JIT penalty on them. A
///      one-sided launch position may not be able to leave until close to 30 min after its
///      last add (the penalty exceeds what it withdraws). Nothing is lost; it only waits.
library BVCCLiquidityGuard {
    using StateLibrary for IPoolManager;

    uint256 internal constant WINDOW = 30 minutes;
    uint16 internal constant DEFAULT_MIN_WIDTH = 400; // ~4 % of price
    uint256 internal constant LAUNCH_DURATION = 5 minutes;
    uint256 internal constant LAUNCH_START_FEE = 800_000; // 80 %

    struct JitPosition {
        uint64 lastAddedAt;
        uint128 debt0; // fees paid out inside the window
        uint128 debt1;
    }

    /// @custom:storage-location erc7201:bvcc.v5.liquidityGuard
    struct Layout {
        uint16 minWidthTicks; // 0 = DEFAULT_MIN_WIDTH
        mapping(PoolId => mapping(bytes32 => JitPosition)) positions;
        mapping(PoolId => uint256) launchStart; // first liquidity add, 0 = none yet
    }

    // keccak256(abi.encode(uint256(keccak256("bvcc.v5.liquidityGuard")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LAYOUT_SLOT = 0xbae6fc7dee56f73f3e34cc164d3a0a50dcc9096fe497b4e8152cab3e3a6b7b00;

    event LiquidityFeeDebtRecorded(PoolId indexed poolId, bytes32 indexed positionKey, uint256 amount0, uint256 amount1);
    event LiquidityPenaltyDonated(PoolId indexed poolId, bytes32 indexed positionKey, uint256 amount0, uint256 amount1);
    event LaunchStarted(PoolId indexed poolId, uint256 endsAt);

    // ============ Callbacks (same arguments as IHooks, reached by DELEGATECALL) ============

    function beforeAddLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata params, bytes calldata)
        external
        view
        returns (bytes4)
    {
        int256 spacing = key.tickSpacing;
        int256 required = ((int256(uint256(minWidthTicks())) + spacing - 1) / spacing) * spacing;
        require(int256(params.tickUpper) - params.tickLower >= required, "Range too narrow");
        return IHooks.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta feeDelta,
        bytes calldata
    ) external returns (bytes4, BalanceDelta) {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        if (l.launchStart[poolId] == 0) {
            l.launchStart[poolId] = block.timestamp;
            emit LaunchStarted(poolId, block.timestamp + LAUNCH_DURATION);
        }
        bytes32 positionKey = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        JitPosition storage p = l.positions[poolId][positionKey];

        if (block.timestamp < uint256(p.lastAddedAt) + WINDOW) {
            _recordDebt(poolId, positionKey, p, feeDelta);
        } else if (p.debt0 != 0 || p.debt1 != 0) {
            p.debt0 = 0;
            p.debt1 = 0;
        }
        p.lastAddedAt = uint64(block.timestamp);
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feeDelta,
        bytes calldata
    ) external returns (bytes4, BalanceDelta hookDelta) {
        PoolId poolId = key.toId();
        bytes32 positionKey = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        JitPosition storage p = _layout().positions[poolId][positionKey];

        uint256 elapsed = block.timestamp - p.lastAddedAt;
        if (elapsed >= WINDOW) {
            if (p.debt0 != 0 || p.debt1 != 0) {
                p.debt0 = 0;
                p.debt1 = 0;
            }
            return (IHooks.afterRemoveLiquidity.selector, hookDelta);
        }

        // Collect inside the window: pay the fees, remember them.
        if (params.liquidityDelta == 0) {
            _recordDebt(poolId, positionKey, p, feeDelta);
            return (IHooks.afterRemoveLiquidity.selector, hookDelta);
        }

        uint256 remaining = WINDOW - elapsed;
        uint256 pen0 = ((_pos(feeDelta.amount0()) + p.debt0) * remaining) / WINDOW;
        uint256 pen1 = ((_pos(feeDelta.amount1()) + p.debt1) * remaining) / WINDOW;
        p.debt0 = 0;
        p.debt1 = 0;
        if (pen0 == 0 && pen1 == 0) return (IHooks.afterRemoveLiquidity.selector, hookDelta);

        // PositionManager needs principal - penalty >= 0 in each token.
        require(
            _pos(delta.amount0() - feeDelta.amount0()) >= pen0 && _pos(delta.amount1() - feeDelta.amount1()) >= pen1,
            "Early exit penalty exceeds withdrawal"
        );
        IPoolManager manager = IPoolManager(msg.sender);
        // Removal waits for the window when nobody in range can receive the donation.
        require(manager.getLiquidity(poolId) > 0, "No LPs in range for penalty");
        manager.donate(key, pen0, pen1, "");
        emit LiquidityPenaltyDonated(poolId, positionKey, pen0, pen1);
        hookDelta = toBalanceDelta(int128(int256(pen0)), int128(int256(pen1)));
        return (IHooks.afterRemoveLiquidity.selector, hookDelta);
    }

    function _recordDebt(PoolId poolId, bytes32 positionKey, JitPosition storage p, BalanceDelta feeDelta) private {
        uint256 f0 = _pos(feeDelta.amount0());
        uint256 f1 = _pos(feeDelta.amount1());
        if (f0 == 0 && f1 == 0) return;
        p.debt0 += uint128(f0);
        p.debt1 += uint128(f1);
        emit LiquidityFeeDebtRecorded(poolId, positionKey, f0, f1);
    }

    // ============ Internal helpers (inlined into the hook) ============

    /// @return fee Launch LP fee now (0 when no launch is running): from 80 % down to
    ///         `normalFee`, the swapper's normal total (LP fee + hook fee).
    function launchFee(PoolId poolId, uint24 normalFee) internal view returns (uint24 fee) {
        uint256 start = _layout().launchStart[poolId];
        if (start == 0 || block.timestamp >= start + LAUNCH_DURATION || normalFee >= LAUNCH_START_FEE) return 0;
        uint256 left = start + LAUNCH_DURATION - block.timestamp;
        fee = uint24(normalFee + ((LAUNCH_START_FEE - normalFee) * left) / LAUNCH_DURATION);
    }

    function launchStart(PoolId poolId) internal view returns (uint256) {
        return _layout().launchStart[poolId];
    }

    function minWidthTicks() internal view returns (uint16 w) {
        w = _layout().minWidthTicks;
        if (w == 0) w = DEFAULT_MIN_WIDTH;
    }

    function setMinWidthTicks(uint16 ticks) internal {
        _layout().minWidthTicks = ticks;
    }

    function position(PoolId poolId, bytes32 positionKey) internal view returns (JitPosition memory) {
        return _layout().positions[poolId][positionKey];
    }

    function _layout() private pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }

    function _pos(int128 x) private pure returns (uint256) {
        return x > 0 ? uint256(uint128(x)) : 0;
    }
}
