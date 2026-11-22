// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {BVCCDynamicFeeHook} from "../../src/BVCCDynamicFeeHook.sol";

/// @notice Random sequences of swaps, liquidity changes, time and admin actions. Each failed
///         property increments a counter that the invariants require to stay at 0.
contract InvariantHandler is Test {
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant CORE_SWAP = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    uint256 internal constant WINDOW = 30 minutes;

    IPoolManager internal manager;
    BVCCDynamicFeeHook internal hook;
    PoolSwapTest internal swapRouter;
    PoolModifyLiquidityTestNoChecks internal liqRouter;
    PoolKey internal key;
    PoolId internal pid;
    address internal admin;

    // Positions the handler controls (owner = liqRouter, distinct salts).
    int24[3] internal lower = [int24(-600), -1200, 0];
    int24[3] internal upper = [int24(600), 0, 1200];
    uint256[3] public liquidity;
    uint256[3] public lastAdd;

    // Property violations.
    uint256 public quoteMismatch;
    uint256 public capViolation;
    uint256 public lockedAfterWindow;
    uint256 public collectReverted;
    bytes public lastExitError;
    bytes public lastCollectError;
    uint256 public lastExitPosition;
    uint256 public lastExitSinceAdd;
    // Coverage.
    uint256 public swaps;
    uint256 public launchSwaps;
    uint256 public exits;
    uint256 public collects;
    uint256 public adds;

    uint160 internal constant MIN_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_LIMIT = TickMath.MAX_SQRT_PRICE - 1;

    constructor(
        IPoolManager manager_,
        BVCCDynamicFeeHook hook_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTestNoChecks liqRouter_,
        PoolKey memory key_,
        address admin_
    ) {
        manager = manager_;
        hook = hook_;
        swapRouter = swapRouter_;
        liqRouter = liqRouter_;
        key = key_;
        pid = key_.toId();
        admin = admin_;
        for (uint256 i; i < 2; i++) {
            MockERC20 t = MockERC20(Currency.unwrap(i == 0 ? key_.currency0 : key_.currency1));
            t.approve(address(swapRouter_), type(uint256).max);
            t.approve(address(liqRouter_), type(uint256).max);
        }
    }

    /// The v4 test routers refund any ETH they hold to the caller. Forge credits the fuzzed
    /// sender with (gas limit - gas used) x tx.gasprice, so a protocol contract picked as
    /// sender would hold phantom ETH; tx.gasprice is 0 outside swaps and those contracts are
    /// excluded as senders (see setUp).
    receive() external payable {}

    // ------------------------------------------------------------------ actions

    function swap(uint256 seed, uint256 amount) external {
        bool zeroForOne = seed & 1 == 0;
        bool exactIn = seed & 2 == 0;
        uint256[4] memory gas = [uint256(1 gwei), 6 gwei, 15 gwei, 25 gwei];
        vm.txGasPrice(gas[(seed >> 2) % 4]);
        address origin = address(uint160(0x1000 + ((seed >> 4) % 3)));
        amount = bound(amount, 1e9, exactIn ? 5 ether : 1 ether);

        (, uint24 lpQuote, uint256 hookQuote,,,) = hook.quoteSwapFee(key, origin, zeroForOne);
        bool launch = !hook.emergencyMode(pid) && block.timestamp < hook.getLaunchStart(pid) + 5 minutes;

        vm.recordLogs();
        vm.prank(address(this), origin);
        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactIn ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? MIN_LIMIT : MAX_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].topics[0] != CORE_SWAP) continue;
                (,,,,, uint24 charged) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                if (charged != lpQuote) quoteMismatch++;
            }
            if (!launch && (lpQuote > 61_362 || uint256(lpQuote) + hookQuote > 75_000)) capViolation++;
            if (launch && lpQuote > 800_000) capViolation++;
            swaps++;
            if (launch) launchSwaps++;
        } catch {}
        vm.txGasPrice(0);
    }

    function addLiquidity(uint256 seed, uint256 amount) external {
        uint256 i = seed % 3;
        amount = bound(amount, 1 ether, 200 ether);
        try liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: lower[i], tickUpper: upper[i], liquidityDelta: int256(amount), salt: bytes32(i + 1)
            }),
            ""
        ) {
            liquidity[i] += amount;
            lastAdd[i] = block.timestamp;
            adds++;
        } catch {}
    }

    /// Full exit. Inside the window it may revert (penalty larger than the principal, or no
    /// LPs in range); after it, it must always work.
    function exit(uint256 seed) external {
        uint256 i = seed % 3;
        if (liquidity[i] == 0) return;
        bool afterWindow = block.timestamp >= lastAdd[i] + WINDOW;
        try liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: lower[i], tickUpper: upper[i], liquidityDelta: -int256(liquidity[i]), salt: bytes32(i + 1)
            }),
            ""
        ) {
            liquidity[i] = 0;
            exits++;
        } catch (bytes memory err) {
            if (afterWindow) {
                lockedAfterWindow++;
                lastExitError = err;
                lastExitPosition = i;
                lastExitSinceAdd = block.timestamp - lastAdd[i];
            }
        }
    }

    /// Collect (zero-liquidity remove) never reverts: inside the window it records debt.
    function collect(uint256 seed) external {
        uint256 i = seed % 3;
        if (liquidity[i] == 0) return;
        try liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lower[i], tickUpper: upper[i], liquidityDelta: 0, salt: bytes32(i + 1)}),
            ""
        ) {
            collects++;
        } catch (bytes memory err) {
            collectReverted++;
            lastCollectError = err;
        }
    }

    function warp(uint256 secs, uint256 blocks) external {
        vm.warp(block.timestamp + bound(secs, 1, 2 hours));
        vm.roll(block.number + bound(blocks, 1, 50));
    }

    function adminAction(uint256 seed, uint256 value) external {
        uint256 action = seed % 6;
        vm.startPrank(admin);
        if (action == 0) {
            try hook.scheduleBaseFee(key, uint24(bound(value, 100, 20_000))) {} catch {}
        } else if (action == 1) {
            try hook.executeBaseFee(key) {} catch {}
        } else if (action == 2) {
            if (hook.emergencyMode(pid)) hook.deactivateEmergencyMode(key);
            else hook.activateEmergencyMode(key);
        } else if (action == 3) {
            (, bool pausedDyn,,) = _flags();
            if (pausedDyn) hook.unpauseDynamicFees(key);
            else hook.pauseDynamicFees(key);
        } else if (action == 4) {
            (,, bool pausedAnti,) = _flags();
            if (pausedAnti) hook.unpauseAntiBot(key);
            else hook.pauseAntiBot(key);
        } else {
            (,,, bool pausedEmerg) = _flags();
            if (pausedEmerg) hook.unpauseEmergencyFees(key);
            else hook.pauseEmergencyFees(key);
        }
        vm.stopPrank();
    }

    function _flags() internal view returns (bool enabled, bool pausedDyn, bool pausedAnti, bool pausedEmerg) {
        (enabled, pausedDyn, pausedAnti, pausedEmerg,,,,,,,,,,,,,,,,,) = hook.dynamicConfigs(pid);
    }
}

contract BVCCInvariantsTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    BVCCDynamicFeeHook internal hook;
    InvariantHandler internal handler;
    PoolKey internal pk;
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
        (pk,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1);
        // Long-term LP that never leaves, so the pool always has liquidity. Its first add
        // starts the launch fee, which the first 5 minutes of each run exercise.
        modifyLiquidityRouter.modifyLiquidity(
            pk, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1000 ether, salt: 0}), ZERO_BYTES
        );

        handler = new InvariantHandler(manager, hook, swapRouter, modifyLiquidityNoChecks, pk, admin);
        MockERC20(Currency.unwrap(currency0)).mint(address(handler), 1e30);
        MockERC20(Currency.unwrap(currency1)).mint(address(handler), 1e30);
        targetContract(address(handler));
        excludeSender(address(manager));
        excludeSender(address(hook));
        excludeSender(address(swapRouter));
        excludeSender(address(modifyLiquidityRouter));
        excludeSender(address(modifyLiquidityNoChecks));
        vm.txGasPrice(0);
    }

    function invariant_quoteEqualsCharged() public view {
        assertEq(handler.quoteMismatch(), 0);
    }

    function invariant_feeCaps() public view {
        assertEq(handler.capViolation(), 0);
    }

    function invariant_nobodyLockedAfterWindow() public {
        if (handler.lockedAfterWindow() != 0) {
            emit log_named_bytes("exit error", handler.lastExitError());
            emit log_named_uint("position", handler.lastExitPosition());
            emit log_named_uint("seconds since last add", handler.lastExitSinceAdd());
        }
        assertEq(handler.lockedAfterWindow(), 0);
    }

    function invariant_collectNeverReverts() public {
        if (handler.collectReverted() != 0) emit log_named_bytes("collect error", handler.lastCollectError());
        assertEq(handler.collectReverted(), 0);
    }

    /// The hook holds ERC-6909 claims only for its own exact-output fees, never LP fees.
    function invariant_claimsAreOnlyHookFees() public view {
        assertEq(manager.balanceOf(address(hook), currency0.toId()), hook.accruedInputClaimFees(Currency.unwrap(currency0)));
        assertEq(manager.balanceOf(address(hook), currency1.toId()), hook.accruedInputClaimFees(Currency.unwrap(currency1)));
    }

    function invariant_baseFeeInRange() public view {
        uint24 base = hook.getPoolBaseFee(pk);
        assertGe(base, 100);
        assertLe(base, 20_000);
    }

    /// Coverage summary (always passes).
    function invariant_zz_coverage() public {
        emit log_named_uint("swaps", handler.swaps());
        emit log_named_uint("launch swaps", handler.launchSwaps());
        emit log_named_uint("adds", handler.adds());
        emit log_named_uint("exits", handler.exits());
        emit log_named_uint("collects", handler.collects());
    }
}

