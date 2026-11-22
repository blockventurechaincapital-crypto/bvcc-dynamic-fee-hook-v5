// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IAccessControl} from "@openzeppelin/access/IAccessControl.sol";

/// @notice Base fee governance for the BVCC hook: who may change a pool's base fee, and when.
/// @dev Deployed library. The hook forwards these calls unchanged through DELEGATECALL (see
///      BVCCDynamicFeeHook._forwardTo), so storage belongs to the hook and msg.sender is the
///      original caller. State lives in an ERC-7201 slot.
///
///      - Every pool has an operator: whoever created it (tx.origin at initialization). The
///        operator may schedule its pool's base fee between 0.01 % and 2 %; it applies 12 h
///        later, both up and down, so nobody can change the fee just before a large swap.
///      - The admin (FEE_MANAGER_ROLE) can schedule any pool's base fee or the default with a
///        6 h delay, assign, replace or remove the operator, and cancel any pending change. An
///        admin change replaces a pending operator change. Removing the operator keeps the
///        current base fee.
///      - The operator hands the role over in two steps: transferOperator, then acceptOperator.
///      - The admin or the pool's operator executes a scheduled pool change once its delay has
///        passed (the default base fee: admin only), within 7 days; after that it expires and
///        must be scheduled again. An operator reserved by the admin before the pool exists is
///        kept when the pool is created.
library BVCCFeeGovernance {
    bytes32 internal constant FEE_MANAGER_ROLE = keccak256("FEE_MANAGER_ROLE");

    uint24 internal constant MIN_BASE_FEE = 100; // 0.01 %
    uint24 internal constant MAX_BASE_FEE = 20_000; // 2 %
    uint24 internal constant DEFAULT_BASE_FEE = 2500; // 0.25 %
    uint256 internal constant ADMIN_DELAY = 6 hours;
    uint256 internal constant OPERATOR_DELAY = 12 hours;
    uint256 internal constant EXECUTION_WINDOW = 7 days;

    struct Pending {
        uint24 fee; // 0 on a pool = back to the default base fee (admin only)
        uint64 effectiveAt; // 0 = nothing pending
        bool byAdmin;
    }

    /// @custom:storage-location erc7201:bvcc.v5.feeGovernance
    struct Layout {
        uint24 defaultBaseFee; // 0 = DEFAULT_BASE_FEE
        Pending pendingDefault;
        mapping(PoolId => uint24) baseFee; // 0 = default
        mapping(PoolId => Pending) pending;
        mapping(PoolId => address) operator;
        mapping(PoolId => address) pendingOperator;
    }

    // keccak256(abi.encode(uint256(keccak256("bvcc.v5.feeGovernance")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LAYOUT_SLOT = 0x0364decca56ff3452876fb4bd9ce6457ebad0cb5693a3495b63c5e411b2ca800;

    event BaseFeeScheduled(PoolId indexed poolId, uint24 fee, uint256 effectiveAt, bool byAdmin);
    event BaseFeeCancelled(PoolId indexed poolId);
    event BaseFeeSet(PoolId indexed poolId, uint24 fee);
    event DefaultBaseFeeScheduled(uint24 fee, uint256 effectiveAt);
    event DefaultBaseFeeCancelled();
    event DefaultBaseFeeSet(uint24 fee);
    event OperatorSet(PoolId indexed poolId, address operator);
    event OperatorTransferStarted(PoolId indexed poolId, address from, address to);

    // ============ Pool base fee ============

    function scheduleBaseFee(PoolKey calldata key, uint24 fee) external {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        bool admin = _isAdmin();
        if (admin) {
            require(fee == 0 || (fee >= MIN_BASE_FEE && fee <= MAX_BASE_FEE), "Base fee out of range");
        } else {
            require(msg.sender == l.operator[poolId] && msg.sender != address(0), "Only admin or operator");
            require(fee >= MIN_BASE_FEE && fee <= MAX_BASE_FEE, "Base fee out of range");
            Pending memory current = l.pending[poolId];
            require(!current.byAdmin || _expired(current), "Admin change pending");
        }
        uint256 effectiveAt = block.timestamp + (admin ? ADMIN_DELAY : OPERATOR_DELAY);
        l.pending[poolId] = Pending(fee, uint64(effectiveAt), admin);
        emit BaseFeeScheduled(poolId, fee, effectiveAt, admin);
    }

    /// @notice Only the admin or the pool's operator applies a change once its delay is over, so
    ///         a third party cannot pick the moment (e.g. right before a known large swap).
    function executeBaseFee(PoolKey calldata key) external {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        require(
            _isAdmin() || (msg.sender == l.operator[poolId] && msg.sender != address(0)), "Only admin or operator"
        );
        Pending memory p = l.pending[poolId];
        _checkExecutable(p);
        delete l.pending[poolId];
        l.baseFee[poolId] = p.fee;
        emit BaseFeeSet(poolId, p.fee);
    }

    /// @notice The admin cancels any pending change; the operator only its own.
    function cancelBaseFee(PoolKey calldata key) external {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        Pending memory p = l.pending[poolId];
        require(p.effectiveAt != 0, "Nothing pending");
        require(_isAdmin() || (!p.byAdmin && msg.sender == l.operator[poolId]), "Only admin or operator");
        delete l.pending[poolId];
        emit BaseFeeCancelled(poolId);
    }

    // ============ Default base fee (admin) ============

    function scheduleDefaultBaseFee(uint24 fee) external {
        require(_isAdmin(), "Only admin");
        require(fee >= MIN_BASE_FEE && fee <= MAX_BASE_FEE, "Base fee out of range");
        uint256 effectiveAt = block.timestamp + ADMIN_DELAY;
        _layout().pendingDefault = Pending(fee, uint64(effectiveAt), true);
        emit DefaultBaseFeeScheduled(fee, effectiveAt);
    }

    function executeDefaultBaseFee() external {
        require(_isAdmin(), "Only admin");
        Layout storage l = _layout();
        Pending memory p = l.pendingDefault;
        _checkExecutable(p);
        delete l.pendingDefault;
        l.defaultBaseFee = p.fee;
        emit DefaultBaseFeeSet(p.fee);
    }

    function cancelDefaultBaseFee() external {
        require(_isAdmin(), "Only admin");
        Layout storage l = _layout();
        require(l.pendingDefault.effectiveAt != 0, "Nothing pending");
        delete l.pendingDefault;
        emit DefaultBaseFeeCancelled();
    }

    // ============ Operator ============

    /// @notice Admin assigns, replaces or removes (address(0)) a pool's operator. The base fee
    ///         stays; a pending operator change and a pending hand-over are dropped.
    function setOperator(PoolKey calldata key, address newOperator) external {
        require(_isAdmin(), "Only admin");
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        l.operator[poolId] = newOperator;
        delete l.pendingOperator[poolId];
        Pending memory p = l.pending[poolId];
        if (p.effectiveAt != 0 && !p.byAdmin) {
            delete l.pending[poolId];
            emit BaseFeeCancelled(poolId);
        }
        emit OperatorSet(poolId, newOperator);
    }

    /// @notice Step 1 of a hand-over by the current operator (address(0) cancels it).
    function transferOperator(PoolKey calldata key, address newOperator) external {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        require(msg.sender == l.operator[poolId] && msg.sender != address(0), "Only operator");
        l.pendingOperator[poolId] = newOperator;
        emit OperatorTransferStarted(poolId, msg.sender, newOperator);
    }

    /// @notice Step 2: the new operator accepts.
    function acceptOperator(PoolKey calldata key) external {
        PoolId poolId = key.toId();
        Layout storage l = _layout();
        require(msg.sender == l.pendingOperator[poolId] && msg.sender != address(0), "Only pending operator");
        l.operator[poolId] = msg.sender;
        delete l.pendingOperator[poolId];
        emit OperatorSet(poolId, msg.sender);
    }

    // ============ Internal helpers (inlined into the hook) ============

    /// @dev At pool creation. An operator the admin assigned before the pool existed (a
    ///      reservation for a project) is kept; otherwise the creator becomes the operator.
    function recordOperator(PoolId poolId, address operator) internal {
        Layout storage l = _layout();
        if (l.operator[poolId] != address(0)) return;
        l.operator[poolId] = operator;
        emit OperatorSet(poolId, operator);
    }

    function baseFeeOf(PoolId poolId) internal view returns (uint24 fee) {
        Layout storage l = _layout();
        fee = l.baseFee[poolId];
        if (fee == 0) fee = l.defaultBaseFee;
        if (fee == 0) fee = DEFAULT_BASE_FEE;
    }

    function operatorOf(PoolId poolId) internal view returns (address) {
        return _layout().operator[poolId];
    }

    function pendingOf(PoolId poolId) internal view returns (Pending memory) {
        return _layout().pending[poolId];
    }

    function _checkExecutable(Pending memory p) private view {
        require(p.effectiveAt != 0, "Nothing pending");
        require(block.timestamp >= p.effectiveAt, "Delay not elapsed");
        require(!_expired(p), "Change expired");
    }

    /// @dev True once a pending change can no longer be executed (also true when none exists).
    function _expired(Pending memory p) private view returns (bool) {
        return block.timestamp > uint256(p.effectiveAt) + EXECUTION_WINDOW;
    }

    function _isAdmin() private view returns (bool) {
        return IAccessControl(address(this)).hasRole(FEE_MANAGER_ROLE, msg.sender);
    }

    function _layout() private pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }
}
