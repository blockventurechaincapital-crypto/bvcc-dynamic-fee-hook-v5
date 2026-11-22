// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @dev Token with a blocklist (like USDC/USDT): transfers from or to a blocked address revert.
contract BlocklistToken is MockERC20 {
    mapping(address => bool) public blocked;

    constructor() MockERC20("Blocklist", "BLK", 6) {}

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!blocked[msg.sender] && !blocked[to], "blocked");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!blocked[from] && !blocked[to], "blocked");
        return super.transferFrom(from, to, amount);
    }
}

/// @notice The hook fee is kept as PoolManager ERC-6909 claims in both swap modes, so a
///         token that blocks the hook cannot make swaps revert, and the admin can still redeem the
///         fees because PoolManager pays the recipient directly.
contract BVCCBlockedTokenTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    address internal treasury = address(0x7EA5);
    BlocklistToken internal blk;
    MockERC20 internal other;
    PoolKey internal pk;
    uint256 internal originSeq = 1;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);
        vm.txGasPrice(1 gwei);
        deployFreshManagerAndRouters();

        blk = new BlocklistToken();
        other = new MockERC20("Other", "OTH", 18);
        address[3] memory spenders = [address(swapRouter), address(modifyLiquidityRouter), address(manager)];
        for (uint256 i; i < 3; i++) {
            blk.approve(spenders[i], type(uint256).max);
            other.approve(spenders[i], type(uint256).max);
        }
        blk.mint(address(this), 1e30);
        other.mint(address(this), 1e30);
        (currency0, currency1) = address(blk) < address(other)
            ? (Currency.wrap(address(blk)), Currency.wrap(address(other)))
            : (Currency.wrap(address(other)), Currency.wrap(address(blk)));

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );
        deployCodeTo("BVCCDynamicFeeHook.sol:BVCCDynamicFeeHook", abi.encode(manager, admin), address(flags));
        hook = BVCCDynamicFeeHook(payable(address(flags)));
        vm.prank(admin);
        hook.setNetworkGasThresholds(5 gwei, 10 gwei, 20 gwei);
        (pk,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        vm.warp(block.timestamp + 5 minutes + 1); // past the launch fee

        blk.setBlocked(address(hook), true); // the hook lands on the token's blocklist
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal {
        vm.prank(address(this), address(uint160(0x5000 + originSeq++)));
        swap(pk, zeroForOne, amountSpecified, ZERO_BYTES);
    }

    /// @dev Direction whose output (exact-input) or input (exact-output) is the blocked token.
    function _blkIsToken0() internal view returns (bool) {
        return Currency.unwrap(currency0) == address(blk);
    }

    /// Exact-input with the blocked token as output: the fee is in that token,
    /// kept as a claim, so the swap does not need a transfer to the hook.
    function test_BlockedToken_exactInputStillSwaps() public {
        bool zeroForOne = !_blkIsToken0(); // output = blocked token
        _swap(zeroForOne, -int256(1 ether));
        uint256 fee = hook.accruedInputClaimFees(address(blk));
        assertGt(fee, 0, "fee accrued as claim");
        assertEq(manager.balanceOf(address(hook), currency0.toId()) + manager.balanceOf(address(hook), currency1.toId()), fee);
        assertEq(blk.balanceOf(address(hook)), 0, "no token transfer to the hook");
    }

    /// Exact-output with the blocked token as input: the fee is a claim too.
    function test_BlockedToken_exactOutputStillSwaps() public {
        bool zeroForOne = _blkIsToken0(); // input = blocked token
        _swap(zeroForOne, int256(1 ether));
        assertGt(hook.accruedInputClaimFees(address(blk)), 0);
        assertEq(blk.balanceOf(address(hook)), 0);
    }

    /// With the hook blocked, the admin still redeems: PoolManager sends to the treasury directly.
    function test_BlockedToken_adminRedeemsWhileHookBlocked() public {
        _swap(!_blkIsToken0(), -int256(1 ether));
        _swap(_blkIsToken0(), int256(1 ether));
        uint256 fee = hook.accruedInputClaimFees(address(blk));
        assertGt(fee, 0);

        vm.prank(admin);
        hook.withdrawInputClaimFees(address(blk), treasury, fee);
        assertEq(blk.balanceOf(treasury), fee, "treasury paid");
        assertEq(hook.accruedInputClaimFees(address(blk)), 0);
        assertEq(manager.balanceOf(address(hook), Currency.wrap(address(blk)).toId()), 0);
    }

    /// A blocked recipient is the only case that fails; another recipient works.
    function test_BlockedToken_blockedRecipientRevertsOtherWorks() public {
        _swap(!_blkIsToken0(), -int256(1 ether));
        uint256 fee = hook.accruedInputClaimFees(address(blk));
        blk.setBlocked(treasury, true);
        vm.prank(admin);
        vm.expectRevert();
        hook.withdrawInputClaimFees(address(blk), treasury, fee);

        vm.prank(admin);
        hook.withdrawInputClaimFees(address(blk), address(0xBEEF), fee);
        assertEq(blk.balanceOf(address(0xBEEF)), fee);
    }

    /// Exact-input fees on the normal token are also claims now, redeemed the same way.
    function test_BlockedToken_otherTokenFeeAlsoClaim() public {
        bool zeroForOne = _blkIsToken0(); // output = other token
        _swap(zeroForOne, -int256(1 ether));
        uint256 fee = hook.accruedInputClaimFees(address(other));
        assertGt(fee, 0);
        assertEq(other.balanceOf(address(hook)), 0);
        vm.prank(admin);
        hook.withdrawInputClaimFees(address(other), treasury, fee);
        assertEq(other.balanceOf(treasury), fee);
    }
}
