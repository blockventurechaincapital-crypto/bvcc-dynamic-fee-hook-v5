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
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @dev Test router that, like the Uniswap v4 periphery routers, reports the account it acts for.
contract MsgSenderRouter is PoolSwapTest {
    address public account;
    uint8 public mode; // 0 normal, 1 revert, 2 empty return, 3 dirty high bits, 4 burn all gas

    constructor(IPoolManager m) PoolSwapTest(m) {}

    function setAccount(address a) external {
        account = a;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function msgSender() external view returns (address) {
        uint8 m = mode;
        if (m == 1) revert("boom");
        if (m == 2) assembly { return(0, 0) }
        if (m == 3) {
            uint256 dirty = uint256(uint160(account)) | (uint256(1) << 200);
            assembly {
                mstore(0, dirty)
                return(0, 32)
            }
        }
        if (m == 4) {
            while (true) {}
        }
        return account;
    }
}

/// @notice The cooldown identifies the swapper by msgSender() of a trusted router, so users of
///         an ERC-4337 bundler (shared tx.origin) do not pay each other's cooldown.
contract BVCCTrustedRouterTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    PoolKey internal pk;
    PoolId internal pid;
    MsgSenderRouter internal router;
    address internal admin = address(0xA11CE);

    address internal constant BUNDLER = address(0xB0B);
    address internal constant ANA = address(0xA0A);
    address internal constant LUIS = address(0x1015);
    bytes32 internal constant CORE_SWAP_TOPIC = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    /// @dev Identity the hook uses for `account` behind a trusted router with tx.origin `origin`.
    function _key(address account, address origin) internal pure returns (address) {
        if (account == origin) return origin;
        return address(uint160(uint256(keccak256(abi.encode(account, origin)))));
    }

    function _deploy(uint256 chainId) internal {
        vm.chainId(chainId);
        vm.warp(1_000_000);
        vm.txGasPrice(0.1 gwei);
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
    }

    function _setUpPool() internal {
        _deploy(31337);
        (pk, pid) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );
        vm.warp(vm.getBlockTimestamp() + 5 minutes + 1); // past the launch fee
        router = new MsgSenderRouter(manager);
        MockERC20(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
        vm.prank(admin);
        hook.setTrustedRouter(address(router), true);
    }

    /// @dev Small swap through `r` with tx.origin `origin`; returns the LP fee the PoolManager charged.
    function _swapVia(PoolSwapTest r, address origin, bool zeroForOne) internal returns (uint24 fee) {
        vm.recordLogs();
        vm.prank(address(this), origin);
        r.swap(
            pk,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(0.01 ether),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(manager) || logs[i].topics[0] != CORE_SWAP_TOPIC) continue;
            (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
            found = true;
        }
        assertTrue(found, "swap event");
    }

    /// @dev LP fee now for an account with no cooldown (the pool's current normal fee).
    function _normalLp(bool zeroForOne) internal view returns (uint24) {
        (, uint24 lp,,,,) = hook.quoteSwapFee(pk, address(0xFFFF), zeroForOne);
        return lp;
    }

    // ------------------------------------------------------------ shared bundler

    /// Two users behind the same bundler: each has its own cooldown.
    function test_Router_bundleUsersDoNotShareCooldown() public {
        _setUpPool();
        router.setAccount(ANA);
        uint24 normal = _normalLp(true);
        assertEq(_swapVia(router, BUNDLER, true), normal, "Ana: first swap");
        router.setAccount(LUIS);
        (,,,, uint24 cd,) = hook.quoteSwapFee(pk, _key(LUIS, BUNDLER), true);
        assertEq(cd, 0, "Luis quote: no cooldown");
        normal = _normalLp(true);
        assertEq(_swapVia(router, BUNDLER, true), normal, "Luis pays the normal fee");
        assertEq(hook.lastSwapTimestamp(pid, _key(ANA, BUNDLER)), vm.getBlockTimestamp());
        assertEq(hook.lastSwapTimestamp(pid, _key(LUIS, BUNDLER)), vm.getBlockTimestamp());
        assertEq(hook.lastSwapTimestamp(pid, BUNDLER), 0, "bundler is not tracked");
        assertEq(hook.lastSwapTimestamp(pid, ANA), 0, "the pair, not the bare account");
    }

    /// With an attacker: dust from the same bundler does not poison the victim.
    function test_Router_attackerDustDoesNotPoisonVictim() public {
        _setUpPool();
        router.setAccount(address(0xBAD));
        _swapVia(router, BUNDLER, false);
        vm.roll(block.number + 1);
        router.setAccount(LUIS);
        uint24 normal = _normalLp(true);
        assertEq(_swapVia(router, BUNDLER, true), normal, "victim not charged +2.5 %");
    }

    /// The same account repeating within 5 minutes through the same bundler still pays.
    function test_Router_sameAccountStillPaysCooldown() public {
        _setUpPool();
        router.setAccount(ANA);
        _swapVia(router, BUNDLER, true);
        vm.warp(vm.getBlockTimestamp() + 299);
        (, uint24 quotedLp,,, uint24 cd,) = hook.quoteSwapFee(pk, _key(ANA, BUNDLER), true);
        assertEq(cd, 25_000, "quote with the pair key shows the cooldown");
        (,,,, uint24 bare,) = hook.quoteSwapFee(pk, ANA, true);
        assertEq(bare, 0, "the bare account is not the key");
        uint24 normal = _normalLp(true);
        uint24 fee = _swapVia(router, BUNDLER, true);
        assertEq(fee, quotedLp, "charged = quote");
        assertGt(fee, normal, "repeat by the same account pays");
        vm.warp(vm.getBlockTimestamp() + 300);
        normal = _normalLp(true);
        assertEq(_swapVia(router, BUNDLER, true), normal, "after 5 minutes: normal");
    }

    // ------------------------------------------------------------ fallback to tx.origin

    function test_Router_untrustedRouterUsesTxOrigin() public {
        _setUpPool();
        vm.prank(admin);
        hook.setTrustedRouter(address(router), false);
        router.setAccount(ANA);
        _swapVia(router, BUNDLER, true);
        router.setAccount(LUIS);
        uint24 normal = _normalLp(true);
        assertGt(_swapVia(router, BUNDLER, true), normal, "untrusted: shared tx.origin pays");
        assertEq(hook.lastSwapTimestamp(pid, ANA), 0);
        assertEq(hook.lastSwapTimestamp(pid, BUNDLER), vm.getBlockTimestamp());
    }

    function test_Router_plainRouterUsesTxOrigin() public {
        _setUpPool();
        // swapRouter (PoolSwapTest) has no msgSender() and is not trusted.
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        _swapVia(swapRouter, BUNDLER, true);
        uint24 normal = _normalLp(true);
        assertGt(_swapVia(swapRouter, BUNDLER, true), normal, "same tx.origin pays");
    }

    function test_Router_zeroAccountFallsBackToTxOrigin() public {
        _setUpPool();
        router.setAccount(address(0));
        _swapVia(router, BUNDLER, true);
        assertEq(hook.lastSwapTimestamp(pid, BUNDLER), vm.getBlockTimestamp());
        assertEq(hook.lastSwapTimestamp(pid, address(0)), 0);
    }

    /// A faulty trusted router never blocks swaps; the hook falls back to tx.origin.
    function _faultyRouterFallsBack(uint8 mode) internal {
        _setUpPool();
        router.setAccount(ANA);
        router.setMode(mode);
        _swapVia(router, BUNDLER, true);
        assertEq(hook.lastSwapTimestamp(pid, BUNDLER), vm.getBlockTimestamp(), "fell back to tx.origin");
    }

    function test_Router_revertingMsgSenderDoesNotBlockSwaps() public {
        _faultyRouterFallsBack(1);
    }

    function test_Router_emptyReturnDoesNotBlockSwaps() public {
        _faultyRouterFallsBack(2);
    }

    function test_Router_dirtyReturnDoesNotBlockSwaps() public {
        _faultyRouterFallsBack(3);
    }

    function test_Router_gasBurnerDoesNotBlockSwaps() public {
        _faultyRouterFallsBack(4);
    }

    /// Users of one aggregator contract (same msgSender, own tx.origin) stay apart.
    function test_Router_aggregatorUsersDoNotShareCooldown() public {
        _setUpPool();
        address aggregator = address(0xA66);
        router.setAccount(aggregator);
        _swapVia(router, address(0xBAD), false); // attacker dust through the aggregator
        vm.roll(block.number + 1);
        uint24 normal = _normalLp(true);
        assertEq(_swapVia(router, address(0x3A71A), true), normal, "next aggregator user pays normal");
        assertEq(hook.lastSwapTimestamp(pid, aggregator), 0, "the aggregator itself is not tracked");
    }

    /// An EOA calling the router itself keeps its own address as identity (quotes as before).
    function test_Router_eoaThroughRouterKeepsItsAddress() public {
        _setUpPool();
        address eoa = address(0xE0A);
        router.setAccount(eoa);
        _swapVia(router, eoa, true);
        assertEq(hook.lastSwapTimestamp(pid, eoa), vm.getBlockTimestamp());
        (,,,, uint24 cd,) = hook.quoteSwapFee(pk, eoa, true);
        assertEq(cd, 25_000, "its own address quotes the cooldown");
    }

    // ------------------------------------------------------------ admin

    function test_Router_onlyAdminSetsRouters() public {
        _setUpPool();
        vm.expectRevert();
        vm.prank(address(0xBAD));
        hook.setTrustedRouter(address(0x1234), true);
        vm.expectEmit(true, false, false, true, address(hook));
        emit BVCCDynamicFeeHook.TrustedRouterSet(address(0x1234), true);
        vm.prank(admin);
        hook.setTrustedRouter(address(0x1234), true);
        assertTrue(hook.trustedRouter(address(0x1234)));
    }

    // ------------------------------------------------------------ built-in list per chain

    /// @dev Deploys on `chainId` from a clean state, so no other chain's list leaks in.
    function _assertTrusted(uint256 chainId, address[] memory routers) internal {
        uint256 snap = vm.snapshotState();
        _deploy(chainId);
        for (uint256 i; i < routers.length; ++i) {
            assertTrue(hook.trustedRouter(routers[i]), "listed router trusted");
        }
        vm.revertToState(snap);
    }

    function _list4(address a, address b, address c, address d) internal pure returns (address[] memory l) {
        l = new address[](d == address(0) ? 3 : 4);
        l[0] = a;
        l[1] = b;
        l[2] = c;
        if (d != address(0)) l[3] = d;
    }

    function test_Router_builtInListPerChain() public {
        _assertTrusted(1, _list4(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af, 0x4C82D1fBFe28C977cBB58D8C7FF8FCF9F70a2cCA, 0x23617e59A5925b2A4Bf75d73ff6711cD0b29De85, 0xab863E752Bf67D8DCDD929EaAe9Be9dc83Fb3BbB));
        _assertTrusted(10, _list4(0x851116D9223fabED8E56C0E6b8Ad0c31d98B3507, 0x8B844f885672f333Bc0042cB669255f93a4C1E6b, 0xC09255D86DB563cBc11C2fCf4a0C512e160111B4, address(0)));
        _assertTrusted(56, _list4(0x1906c1d672b88cD1B9aC7593301cA990F94Eae07, 0x8B844f885672f333Bc0042cB669255f93a4C1E6b, 0xDc264714F68d84CF29BC605589405E78bDBE7C9f, address(0)));
        _assertTrusted(130, _list4(0xEf740bf23aCaE26f6492B10de645D6B98dC8Eaf3, 0xFdf682F51FE81Aa4898F0AE2163d8A55c127fbC7, 0xD1b797D92d87B688193A2B976eFc8D577D204343, address(0)));
        _assertTrusted(137, _list4(0x1095692A6237d83C6a72F3F5eFEdb9A670C49223, 0x8B844f885672f333Bc0042cB669255f93a4C1E6b, 0xDc264714F68d84CF29BC605589405E78bDBE7C9f, address(0)));
        _assertTrusted(8453, _list4(0x6fF5693b99212Da76ad316178A184AB56D299b43, 0xFdf682F51FE81Aa4898F0AE2163d8A55c127fbC7, 0xd6145b2D3F379919E8CdEda7B97e37c4b2Ca9c40, 0xBE2257d1aAfBE6B73F67A9ac971C2F0B344Bb3c5));
        _assertTrusted(42161, _list4(0xA51afAFe0263b40EdaEf0Df8781eA9aa03E381a3, 0x8B844f885672f333Bc0042cB669255f93a4C1E6b, 0x2d01411773c8C24805306E89A41F7855C3c4Fe65, address(0)));
        _assertTrusted(59144, _list4(0x661E93cca42AfacB172121EF892830cA3b70F08d, 0xBA548cE7A95f87Bc66a0C7c6eAB1e428735F8b57, 0xDc264714F68d84CF29BC605589405E78bDBE7C9f, address(0)));
        address[] memory rh = new address[](2);
        rh[0] = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
        rh[1] = 0x204FAca1764B154221e35c0d20aBb3c525710498;
        _assertTrusted(4663, rh);
    }

    /// A router of one chain is not trusted on another (BNB's v2.0 router on Polygon, etc.).
    function test_Router_listIsPerChain() public {
        uint256 snap = vm.snapshotState();
        _deploy(137);
        assertFalse(hook.trustedRouter(0x1906c1d672b88cD1B9aC7593301cA990F94Eae07), "BNB router not on Polygon");
        vm.revertToState(snap);
        _deploy(999_999);
        assertFalse(hook.trustedRouter(0x8B844f885672f333Bc0042cB669255f93a4C1E6b), "unlisted chain: none");
    }
}
