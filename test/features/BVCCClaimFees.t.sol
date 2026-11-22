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
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {MockV4Router} from "v4-periphery/test/mocks/MockV4Router.sol";
import {Plan, Planner} from "v4-periphery/test/shared/Planner.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {PathKey} from "v4-periphery/src/libraries/PathKey.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @dev Recipient whose receive() reverts.
contract ClaimsRejectNative {
    receive() external payable {
        revert("no ETH");
    }
}

/// @dev Recipient that tries to re-enter the hook (it holds HOOK_FEE_MANAGER_ROLE in the test)
///      or to call the hook's unlockCallback / unlock the PoolManager while the hook's unlock runs.
contract ClaimsReenter {
    BVCCDynamicFeeHook internal hook;
    IPoolManager internal manager;
    uint8 public mode; // 1 withdraw again, 2 call unlockCallback, 3 manager.unlock
    bool public innerOk;

    constructor(BVCCDynamicFeeHook h, IPoolManager m) {
        hook = h;
        manager = m;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    receive() external payable {
        if (mode == 1) {
            hook.withdrawInputClaimFees(address(0), address(this), 1);
        } else if (mode == 2) {
            hook.unlockCallback(abi.encode(Currency.wrap(address(0)), address(this), uint256(1)));
        } else if (mode == 3) {
            manager.unlock("");
        }
    }

    function unlockCallback(bytes calldata) external pure returns (bytes memory) {
        return "";
    }
}

/// @dev Third party that, holding the PoolManager unlock, tries to burn or move the hook's claims.
contract ClaimsThief is IUnlockCallback {
    IPoolManager internal manager;
    address internal victim;
    uint256 internal id;

    constructor(IPoolManager m) {
        manager = m;
    }

    function burnVictim(address v, uint256 i) external {
        victim = v;
        id = i;
        manager.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        manager.burn(victim, id, 1);
        manager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), 1);
        return "";
    }
}

/// @notice Hook fees as PoolManager ERC-6909 claims: fee amount and currency in every swap
///         mode, PoolSwapTest and V4Router flows, withdrawals, guards and the accrued == claims invariant.
contract BVCCClaimFeesTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    address internal admin = address(0xA11CE);
    MockERC20 internal t6; // 6 decimals
    MockERC20 internal t18; // 18 decimals
    MockERC20 internal t18b; // 18 decimals
    PoolKey internal pkA; // t6 / t18
    PoolKey internal pkN; // ETH / t18
    PoolKey internal pkB; // t18 / t18b
    MockV4Router internal v4r;
    uint256 internal originSeq = 1;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);
        vm.txGasPrice(1 gwei);
        deployFreshManagerAndRouters();
        v4r = new MockV4Router(manager);
        vm.deal(address(this), 1e30);

        t6 = new MockERC20("Six", "SIX", 6);
        t18 = new MockERC20("Eighteen", "EIG", 18);
        t18b = new MockERC20("EighteenB", "EIB", 18);
        MockERC20[3] memory ts = [t6, t18, t18b];
        address[4] memory spenders = [address(swapRouter), address(modifyLiquidityRouter), address(manager), address(v4r)];
        for (uint256 i; i < 3; i++) {
            ts[i].mint(address(this), 1e40);
            for (uint256 j; j < 4; j++) {
                ts[i].approve(spenders[j], type(uint256).max);
            }
        }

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

        pkA = _pool(Currency.wrap(address(t6)), Currency.wrap(address(t18)), 1e30); // ~1e12 t18 per t6 raw
        pkN = _pool(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(t18)), 1000 ether);
        pkB = _pool(Currency.wrap(address(t18)), Currency.wrap(address(t18b)), 1000 ether);
        vm.warp(block.timestamp + 5 minutes + 1); // past the launch fee
    }

    function _pool(Currency a, Currency b, uint256 liq) internal returns (PoolKey memory k) {
        (Currency c0, Currency c1) = Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
        (k,) = initPool(c0, c1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        _addLiq(k, int256(liq));
    }

    function _addLiq(PoolKey memory k, int256 liq) internal {
        uint256 v = k.currency0.isAddressZero() ? 10_000 ether : 0;
        modifyLiquidityRouter.modifyLiquidity{value: v}(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: liq, salt: 0}), ZERO_BYTES
        );
    }

    // ------------------------------------------------------------------ helpers

    function _bal(Currency c, address who) internal view returns (uint256) {
        return c.isAddressZero() ? who.balance : MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    /// Everything the hook holds in `c`: direct balance + ERC-6909 claims (version independent).
    function _hookHold(Currency c) internal view returns (uint256) {
        return _bal(c, address(hook)) + manager.balanceOf(address(hook), c.toId());
    }

    struct Snap {
        uint256 me0;
        uint256 me1;
        uint256 pm0;
        uint256 pm1;
        uint256 hk0;
        uint256 hk1;
        uint256 hb0;
        uint256 hb1;
    }

    function _snap(PoolKey memory k) internal view returns (Snap memory s) {
        s.me0 = _bal(k.currency0, address(this));
        s.me1 = _bal(k.currency1, address(this));
        s.pm0 = _bal(k.currency0, address(manager));
        s.pm1 = _bal(k.currency1, address(manager));
        s.hk0 = _hookHold(k.currency0);
        s.hk1 = _hookHold(k.currency1);
        s.hb0 = _bal(k.currency0, address(hook));
        s.hb1 = _bal(k.currency1, address(hook));
    }

    struct Result {
        int256 me0; // swapper net change
        int256 me1;
        uint256 hookFee; // what the hook got (balance + claims)
        uint256 gas;
    }

    /// Swap through PoolSwapTest from a fresh tx.origin; checks conservation and the quote.
    function _swapChecked(PoolKey memory k, bool zfo, int256 amt, bool takeClaims, bytes memory hd)
        internal
        returns (Result memory r)
    {
        address origin = address(uint160(0x5000 + originSeq++));
        (,, uint256 qHookPpm,,,) = hook.quoteSwapFee(k, origin, zfo);
        Snap memory a = _snap(k);
        uint256 v = (k.currency0.isAddressZero() && zfo) ? 1_000 ether : 0;
        uint256 g = gasleft();
        vm.prank(address(this), origin);
        BalanceDelta d = swapRouter.swap{value: v}(
            k,
            SwapParams({
                zeroForOne: zfo,
                amountSpecified: amt,
                sqrtPriceLimitX96: zfo ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: takeClaims, settleUsingBurn: false}),
            hd
        );
        r.gas = g - gasleft();
        Snap memory b = _snap(k);
        r.me0 = int256(b.me0) - int256(a.me0);
        r.me1 = int256(b.me1) - int256(a.me1);
        // swapper's router delta equals the realized change (no claims taken path)
        if (!takeClaims) {
            assertEq(r.me0, int256(d.amount0()), "delta0 = realized");
            assertEq(r.me1, int256(d.amount1()), "delta1 = realized");
        }
        uint256 f0 = b.hk0 - a.hk0;
        uint256 f1 = b.hk1 - a.hk1;
        assertTrue(f0 == 0 || f1 == 0, "fee in one currency only");
        r.hookFee = f0 + f1;
        // Hook ERC20/native balance never moves on a swap (fees are ERC-6909 claims)
        assertEq(b.hb0, a.hb0, "hook token0 balance moved");
        assertEq(b.hb1, a.hb1, "hook token1 balance moved");
        // Conservation: tokens only moved swapper <-> PoolManager <-> hook balance
        if (!takeClaims) {
            assertEq(int256(b.pm0) - int256(a.pm0), -r.me0 - (int256(b.hb0) - int256(a.hb0)), "PM token0 conservation");
            assertEq(int256(b.pm1) - int256(a.pm1), -r.me1 - (int256(b.hb1) - int256(a.hb1)), "PM token1 conservation");
        }
        // Fee = quote x basis: exact-in on gross output, exact-out on real input
        bool exactIn = amt < 0;
        int256 outD = zfo ? int256(d.amount1()) : int256(d.amount0());
        int256 inD = zfo ? int256(d.amount0()) : int256(d.amount1());
        // afterSwap sees the pool delta (before the hook's return delta); the router delta includes the fee
        uint256 basis = exactIn ? uint256(outD) + r.hookFee : uint256(-inD) - r.hookFee;
        assertEq(r.hookFee, basis * qHookPpm / 1e6, "fee = quote");
        // Fee currency: exact-in -> output, exact-out -> input
        bool feeIs0 = exactIn ? !zfo : zfo;
        if (r.hookFee > 0) assertEq(feeIs0 ? f0 : f1, r.hookFee, "fee currency");
        _assertClaimInvariant();
    }

    function _assertClaimInvariant() internal view {
        address[4] memory toks = [address(0), address(t6), address(t18), address(t18b)];
        for (uint256 i; i < 4; i++) {
            assertEq(
                hook.accruedInputClaimFees(toks[i]),
                manager.balanceOf(address(hook), Currency.wrap(toks[i]).toId()),
                "accrued == claims"
            );
        }
    }

    // ------------------------------------------------------------------ 1. matrix

    /// Matrix: both pools (6/18 dec, native ETH), both directions, exact-in/out, dust..large,
    /// takeClaims on/off, arbitrary hookData. 
    function test_Claims_matrix() public {
        PoolKey[2] memory ks = [pkA, pkN];
        int256[3] memory amts = [int256(1000), int256(1e6), int256(1e15)];
        for (uint256 p; p < 2; p++) {
            for (uint256 z; z < 2; z++) {
                for (uint256 e; e < 2; e++) {
                    for (uint256 i; i < 3; i++) {
                        int256 amt = e == 0 ? -amts[i] : amts[i];
                        Result memory r = _swapChecked(ks[p], z == 0, amt, false, hex"DEADBEEF");
                        emit log_named_string(
                            "case",
                            string.concat(
                                vm.toString(p), "/", vm.toString(z), "/", vm.toString(e), "/", vm.toString(i),
                                " me0=", vm.toString(r.me0), " me1=", vm.toString(r.me1),
                                " fee=", vm.toString(r.hookFee), " gas=", vm.toString(r.gas)
                            )
                        );
                    }
                }
            }
        }
    }

    /// Same as before for the swapper when the output is taken as claims.
    function test_Claims_takeClaimsRouterSetting() public {
        Result memory r = _swapChecked(pkA, true, -1e6, true, ZERO_BYTES);
        assertGt(r.hookFee, 0);
        r = _swapChecked(pkN, false, -1 ether, true, ZERO_BYTES); // fee in ETH claims (id 0)
        assertGt(hook.accruedInputClaimFees(address(0)), 0);
    }

    /// Dust: fee rounds to 0 -> no mint, no InputClaimFeeAccrued, swap still works.
    function test_Claims_dustNoMint() public {
        vm.recordLogs();
        Result memory r = _swapChecked(pkB, true, -100, false, ZERO_BYTES);
        assertEq(r.hookFee, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("InputClaimFeeAccrued(bytes32,address,uint256)");
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics.length == 0 || logs[i].topics[0] != sig, "no accrual event");
        }
    }

    /// Emergency mode: hook fee still charged as claims.
    function test_Claims_emergencyStillClaims() public {
        vm.prank(admin);
        hook.activateEmergencyMode(pkB);
        Result memory r = _swapChecked(pkB, true, -1 ether, false, ZERO_BYTES);
        assertGt(r.hookFee, 0);
        r = _swapChecked(pkB, false, 1 ether, false, ZERO_BYTES);
        assertGt(r.hookFee, 0);
    }

    /// Launch fee: no hook fee, no claim, swap works (both modes).
    function test_Claims_launchNoHookFee() public {
        MockERC20 x = new MockERC20("X", "X", 18);
        x.mint(address(this), 1e40);
        x.approve(address(swapRouter), type(uint256).max);
        x.approve(address(modifyLiquidityRouter), type(uint256).max);
        PoolKey memory k = _pool(Currency.wrap(address(x)), Currency.wrap(address(t18)), 1000 ether);
        Result memory r = _swapChecked(k, true, -1 ether, false, ZERO_BYTES);
        assertEq(r.hookFee, 0, "launch: no hook fee");
        r = _swapChecked(k, false, 1 ether, false, ZERO_BYTES);
        assertEq(r.hookFee, 0, "launch: no hook fee exact-out");
    }

    // ------------------------------------------------------------------ 2. V4Router patterns

    function _v4Exec(bytes memory data, uint256 value) internal {
        vm.prank(address(this), address(uint160(0x9000 + originSeq++)));
        v4r.executeActions{value: value}(data);
    }

    function test_Claims_v4RouterSingleExactInOut() public {
        Snap memory a = _snap(pkA);
        uint256 c0 = _hookHold(pkA.currency0);
        uint256 c1 = _hookHold(pkA.currency1);
        // exact-in single, settle all / take all
        Plan memory plan = Planner.init();
        plan = plan.add(
            Actions.SWAP_EXACT_IN_SINGLE,
            abi.encode(IV4Router.ExactInputSingleParams(pkA, true, uint128(1e6), 0, hex"01"))
        );
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(pkA.currency0, type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(pkA.currency1, 0));
        _v4Exec(plan.encode(), 0);
        assertGt(_hookHold(pkA.currency1), c1, "fee in output (t18) claims");
        // exact-out single
        plan = Planner.init();
        plan = plan.add(
            Actions.SWAP_EXACT_OUT_SINGLE,
            abi.encode(IV4Router.ExactOutputSingleParams(pkA, false, uint128(1e5), type(uint128).max, ""))
        );
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(pkA.currency1, type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(pkA.currency0, 0));
        _v4Exec(plan.encode(), 0);
        assertGt(_hookHold(pkA.currency1), c1, "fee in input (t18) claims");
        assertEq(_hookHold(pkA.currency0), c0);
        Snap memory b = _snap(pkA);
        // conservation over both: PM gains exactly what the swapper lost (fees stay in PM as claims)
        assertEq(int256(b.pm0) - int256(a.pm0), int256(a.me0) - int256(b.me0));
        assertEq(int256(b.pm1) - int256(a.pm1), int256(a.me1) - int256(b.me1));
        assertEq(_bal(pkA.currency1, address(hook)), 0);
        _assertClaimInvariant();
    }

    /// Multi-hop ETH -> t18 -> t6 exact-in and t6 <- t18 <- ETH exact-out: one claim per hop.
    function test_Claims_v4RouterMultiHopNative() public {
        PathKey[] memory path = new PathKey[](2);
        path[0] = PathKey(Currency.wrap(address(t18)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)), hex"AA");
        path[1] = PathKey(Currency.wrap(address(t6)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)), "");
        uint256 meEth = address(this).balance;
        uint256 me6 = t6.balanceOf(address(this));
        Plan memory plan = Planner.init();
        plan = plan.add(
            Actions.SWAP_EXACT_IN,
            abi.encode(IV4Router.ExactInputParams(CurrencyLibrary.ADDRESS_ZERO, path, uint128(0.01 ether), 0))
        );
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(CurrencyLibrary.ADDRESS_ZERO, type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(address(t6)), 0));
        _v4Exec(plan.encode(), 0.01 ether);
        assertEq(meEth - address(this).balance, 0.01 ether);
        assertGt(t6.balanceOf(address(this)), me6);
        assertGt(hook.accruedInputClaimFees(address(t18)), 0, "hop1 fee (t18 out)");
        assertGt(hook.accruedInputClaimFees(address(t6)), 0, "hop2 fee (t6 out)");
        _assertClaimInvariant();

        // exact-out multi-hop: want 1e5 t6, pay ETH
        PathKey[] memory pathOut = new PathKey[](2);
        pathOut[0] = PathKey(CurrencyLibrary.ADDRESS_ZERO, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)), "");
        pathOut[1] = PathKey(Currency.wrap(address(t18)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)), "");
        uint256 ethClaimBefore = hook.accruedInputClaimFees(address(0));
        plan = Planner.init();
        plan = plan.add(
            Actions.SWAP_EXACT_OUT,
            abi.encode(IV4Router.ExactOutputParams(Currency.wrap(address(t6)), pathOut, uint128(1e5), type(uint128).max))
        );
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(CurrencyLibrary.ADDRESS_ZERO, type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(address(t6)), 0));
        vm.prank(address(this), address(uint160(0x9000 + originSeq++)));
        v4r.executeActionsAndSweepExcessETH{value: 1 ether}(plan.encode());
        assertGt(hook.accruedInputClaimFees(address(0)), ethClaimBefore, "exact-out fee in ETH claims");
        _assertClaimInvariant();
    }

    // ------------------------------------------------------------------ 3. withdrawals

    function _accrueEth() internal returns (uint256 fee) {
        _swapChecked(pkN, false, -1 ether, false, ZERO_BYTES); // output ETH -> fee in ETH claims
        fee = hook.accruedInputClaimFees(address(0));
        assertGt(fee, 0);
    }

    function test_Claims_withdrawOnlyRole(address caller) public {
        vm.assume(caller != admin);
        uint256 fee = _accrueEth();
        vm.prank(caller);
        vm.expectRevert();
        hook.withdrawInputClaimFees(address(0), caller, fee);
    }

    function test_Claims_withdrawNativeAndNoDouble() public {
        uint256 fee = _accrueEth();
        address payable to = payable(address(0xBEEF01));
        vm.prank(admin);
        hook.withdrawInputClaimFees(address(0), to, fee);
        assertEq(to.balance, fee);
        assertEq(manager.balanceOf(address(hook), 0), 0);
        vm.prank(admin);
        vm.expectRevert(bytes("Low accrued claims"));
        hook.withdrawInputClaimFees(address(0), to, 1);
        _assertClaimInvariant();
    }

    function test_Claims_withdrawNativeToRevertingContract() public {
        uint256 fee = _accrueEth();
        ClaimsRejectNative bad = new ClaimsRejectNative();
        vm.prank(admin);
        vm.expectRevert();
        hook.withdrawInputClaimFees(address(0), address(bad), fee);
        assertEq(hook.accruedInputClaimFees(address(0)), fee, "state restored");
        assertEq(manager.balanceOf(address(hook), 0), fee, "claims intact");
        vm.prank(admin);
        hook.withdrawInputClaimFees(address(0), address(0xBEEF02), fee);
        assertEq(address(0xBEEF02).balance, fee);
    }

    function test_Claims_withdrawReentrancyAndCallbackGuards() public {
        uint256 fee = _accrueEth();
        ClaimsReenter r = new ClaimsReenter(hook, manager);
        bytes32 role = hook.HOOK_FEE_MANAGER_ROLE();
        vm.prank(admin);
        hook.grantRole(role, address(r));
        for (uint8 m = 1; m <= 3; m++) {
            r.setMode(m);
            vm.prank(admin);
            vm.expectRevert();
            hook.withdrawInputClaimFees(address(0), address(r), fee / 2);
            assertEq(hook.accruedInputClaimFees(address(0)), fee);
        }
        // direct call to unlockCallback from anyone
        vm.expectRevert(bytes("Only PoolManager"));
        hook.unlockCallback(abi.encode(CurrencyLibrary.ADDRESS_ZERO, address(this), uint256(1)));
        _assertClaimInvariant();
    }

    /// A third party cannot burn, transferFrom or otherwise move the hook's claims.
    function test_Claims_thirdPartyCannotMoveHookClaims() public {
        _accrueEth();
        ClaimsThief thief = new ClaimsThief(manager);
        vm.expectRevert();
        thief.burnVictim(address(hook), 0);
        vm.expectRevert();
        manager.transferFrom(address(hook), address(this), 0, 1);
        assertFalse(manager.isOperator(address(hook), address(this)));
        assertFalse(manager.isOperator(address(hook), address(swapRouter)));
        assertFalse(manager.isOperator(address(hook), address(v4r)));
        assertEq(manager.allowance(address(hook), address(this), 0), 0);
        _assertClaimInvariant();
    }

    /// Claims sent to the hook by a third party break accrued == balanceOf in the "more claims"
    /// direction only; the excess is not withdrawable (trapped). Documents the behaviour.
    function test_Claims_donatedClaimsAreTrapped() public {
        uint256 fee = _accrueEth();
        // someone mints claims for themselves and transfers them to the hook
        swapRouter.swap{value: 2 ether}(
            pkN,
            SwapParams({zeroForOne: false, amountSpecified: -1 ether, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: true, settleUsingBurn: false}),
            ZERO_BYTES
        );
        uint256 mine = manager.balanceOf(address(this), 0);
        assertGt(mine, 0);
        manager.transfer(address(hook), 0, mine);
        uint256 accrued = hook.accruedInputClaimFees(address(0));
        assertEq(manager.balanceOf(address(hook), 0), accrued + mine, "excess claims");
        vm.prank(admin);
        vm.expectRevert(bytes("Low accrued claims"));
        hook.withdrawInputClaimFees(address(0), address(0xBEEF03), accrued + 1);
        vm.prank(admin);
        hook.withdrawInputClaimFees(address(0), address(0xBEEF03), accrued);
        assertEq(manager.balanceOf(address(hook), 0), mine, "donation stays trapped");
        fee;
    }

    // ------------------------------------------------------------------ 4. fuzz: sequences

    /// Random swaps (both pools/modes/directions), early LP exits with penalty donations,
    /// emergency toggles and partial withdrawals: accrued == claims always, withdrawals pay exactly.
    function testFuzz_Claims_claimsInvariantSequence(uint256 seed) public {
        PoolKey[3] memory ks = [pkA, pkN, pkB];
        // JIT LP on pkB that will exit early (penalty donation path)
        modifyLiquidityRouter.modifyLiquidity(
            pkB, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 10 ether, salt: bytes32(uint256(7))}), ZERO_BYTES
        );
        for (uint256 i; i < 12; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 op = r % 10;
            if (op < 7) {
                PoolKey memory k = ks[(r >> 8) % 3];
                bool zfo = (r >> 16) & 1 == 1;
                bool exactIn = (r >> 17) & 1 == 1;
                uint256 mag = bound(r >> 24, 1, k.currency0.isAddressZero() ? 5 ether : 1e18);
                if (address(uint160(Currency.unwrap(k.currency0))) == address(t6)) mag = bound(r >> 24, 1, 1e9);
                _swapChecked(k, zfo, exactIn ? -int256(mag) : int256(mag), (r >> 18) & 1 == 1, "");
            } else if (op == 7) {
                address[4] memory toks = [address(0), address(t6), address(t18), address(t18b)];
                address tok = toks[(r >> 8) % 4];
                uint256 acc = hook.accruedInputClaimFees(tok);
                if (acc > 0) {
                    uint256 amt = bound(r >> 32, 1, acc);
                    address to = address(uint160(0xD000 + i));
                    uint256 before = _bal(Currency.wrap(tok), to);
                    vm.prank(admin);
                    hook.withdrawInputClaimFees(tok, to, amt);
                    assertEq(_bal(Currency.wrap(tok), to) - before, amt, "withdraw pays exactly");
                }
            } else if (op == 8) {
                vm.warp(block.timestamp + 60);
                // early exit with penalty (donation) if possible
                try modifyLiquidityRouter.modifyLiquidity(
                    pkB,
                    ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: -1 ether, salt: bytes32(uint256(7))}),
                    ZERO_BYTES
                ) {} catch {}
            } else {
                bool em = hook.emergencyMode(pkA.toId());
                vm.prank(admin);
                if (em) hook.deactivateEmergencyMode(pkA);
                else hook.activateEmergencyMode(pkA);
            }
            _assertClaimInvariant();
            assertEq(_bal(CurrencyLibrary.ADDRESS_ZERO, address(hook)), 0);
            assertEq(t6.balanceOf(address(hook)), 0);
            assertEq(t18.balanceOf(address(hook)), 0);
            assertEq(t18b.balanceOf(address(hook)), 0);
        }
        // everything withdrawable at the end
        address[4] memory all = [address(0), address(t6), address(t18), address(t18b)];
        for (uint256 j; j < 4; j++) {
            uint256 acc = hook.accruedInputClaimFees(all[j]);
            if (acc == 0) continue;
            vm.prank(admin);
            hook.withdrawInputClaimFees(all[j], address(0xE0E0), acc);
            assertEq(manager.balanceOf(address(hook), Currency.wrap(all[j]).toId()), 0);
        }
    }
}
