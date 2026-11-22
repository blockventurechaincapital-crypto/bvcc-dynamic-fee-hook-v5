// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BaseHook} from "@uniswap/v4-periphery/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {AccessControl} from "@openzeppelin/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/utils/ReentrancyGuard.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {BVCCLiquidityGuard} from "./BVCCLiquidityGuard.sol";
import {BVCCFeeGovernance} from "./BVCCFeeGovernance.sol";

/// @notice Uniswap v4 periphery routers expose the account that called them.
interface IMsgSender {
    function msgSender() external view returns (address);
}

/**
 * @title BVCC Dynamic Fee Hook v5
 * @author BlockVenture Chain Capital
 * @notice Uniswap v4 hook that protects LPs: dynamic LP fee, anti-bot surcharges, launch fee and
 *         anti-JIT liquidity rules
 * @dev LP fee from volatility, volume and gas level; see README.md
 */
contract BVCCDynamicFeeHook is BaseHook, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 public constant FEE_MANAGER_ROLE = keccak256("FEE_MANAGER_ROLE");
    bytes32 public constant HOOK_FEE_MANAGER_ROLE = keccak256("HOOK_FEE_MANAGER_ROLE");
    bytes32 public constant PAUSE_MANAGER_ROLE = keccak256("PAUSE_MANAGER_ROLE");

    uint24 public constant REPEAT_PENALTY_FEE = 25_000;
    uint256 public constant COOLDOWN_SECONDS = 300;
    // ---------------------------------------------------------------- v5 fee model
    // Glossary (all values in ppm, 1,000,000 = 100 %):
    //   F         "final fee": base or gas/dynamic fee plus cooldown and reversal surcharges,
    //             capped at MAX_FINAL_FEE. Every cap, preview and emergency setting is in F.
    //   LP fee    0.9 F. The PoolManager charges it on the input and gives it to LPs.
    //   hook fee  max(F / 5, 0.025 %). Exact-input: taken from the output.
    //             Exact-output: charged on the real input as an ERC-6909 claim.
    //   total     LP fee + hook fee, at most 1.1 F <= MAX_SWAPPER_FEE (7.5 %).
    // Fixed constants: BlockVenture cannot raise its share.
    uint256 public constant HOOK_FEE_SHARE_DIVISOR = 5; // 20 % of F
    uint256 public constant MIN_HOOK_FEE_PPM = 250; // 0.025 %
    uint256 public constant LP_KEEPS_NUM = 9; // LPs keep 9/10 of F
    uint256 public constant LP_KEEPS_DEN = 10;
    uint256 public constant PPM = 1_000_000;
    /// @notice Max F. Chosen so the total stays within MAX_SWAPPER_FEE:
    ///         0.9 x 68,181 + 68,181 / 5 = 61,362 + 13,636 = 74,998 <= 75,000.
    uint24 public constant MAX_FINAL_FEE = 68_181;
    bytes32 private constant FINAL_FEE_TSLOT = keccak256("bvcc.v5.finalFee");
    uint256 private constant LAUNCH_TAG = 1 << 24; // launch swap: LPs take it all, no hook fee
    uint24 public constant MAX_BASE_FEE = 20_000; // 2 %, highest base fee (BVCCFeeGovernance)
    /// @notice Single rule: F before surcharges never exceeds base fee + 2 %, at any gas level.
    uint256 public constant RULE_MARGIN = 20_000;
    /// @notice Gas multipliers are at least the largest dynamic multiplier (x4 volatility x
    ///         x1.4 volume), so high gas never charges less than normal gas.
    uint24 public constant MIN_GAS_MULTIPLIER = 56_000;
    /// @notice Max total the swapper pays (LP fee + hook fee): 7.5 %. Not a value of F.
    uint24 public constant MAX_SWAPPER_FEE = 75_000;
    uint256 public constant SNAPSHOT_INTERVAL = 900;
    uint256 public constant HOUR_SECONDS = 3600;
    /// @notice Hours of volume history needed before the volume multiplier leaves x1.
    uint8 public constant MIN_VOLUME_HOURS = 6;

    // Reversal surcharge (no identity needed).
    // Time runs in 12-second buckets. An anchor is the pool tick before the first swap of each
    // bucket; anchors live 6 buckets (the current one and the 5 previous ones), so a move stays
    // covered for at least 60 seconds (at most 72) on every chain, whatever its block time. A
    // swap that moves the price back toward an anchor pays a surcharge based on the farthest
    // the price went from that anchor since then (not where it is now), so splitting the
    // reversal does not avoid the surcharge.
    uint256 public constant REVERSAL_BUCKET_SECONDS = 12;
    // The window length is fixed by the packing below (6 entries, MASK_VALID = 0x3f), not by this
    // constant alone: change all of them together.
    uint256 public constant REVERSAL_WINDOW_BUCKETS = 6;
    uint256 public constant REVERSAL_TIER1_TICKS = 300; // default per pool
    uint256 public constant MIN_REVERSAL_TIER1_TICKS = 100; // admin range per pool: 100-1,000
    uint256 public constant MAX_REVERSAL_TIER1_TICKS = 1_000;
    uint256 public constant REVERSAL_THRESHOLD_DELAY = 6 hours;
    uint256 public constant REVERSAL_TIER2_TICKS = 10_000;
    uint24 public constant REVERSAL_TIER1_FEE = 10_000;
    uint24 public constant REVERSAL_TIER2_FEE = 25_000;
    // Window layout (2 slots per pool). Entry = anchor | low << 24 | high << 48 (int24 each),
    // 72 bits; entry `age` is the bucket (lastBucket - age). Slot 0: ages 0-2. Slot 1: ages 3-5,
    // validity mask at bit 216, lastBucket at bit 222. Invalid entries are always zero.
    uint256 private constant ENTRY_BITS = 72;
    uint256 private constant MASK_SLOT0 = (uint256(1) << 216) - 1;
    uint256 private constant MASK_SLOT1 = (uint256(1) << 216) - 1;
    uint256 private constant MASK_TICK = 0xffffff;
    uint256 private constant MASK_VALID = 0x3f;
    uint256 private constant WINDOW_VALID_SHIFT = 216;
    uint256 private constant WINDOW_BUCKET_SHIFT = 222;

    struct NetworkConfig {
        uint256 normalGasThreshold;
        uint256 highGasThreshold;
        uint256 veryHighGasThreshold;
        uint24 highGasMultiplier;
        uint24 veryHighGasMultiplier;
        uint24 extremeGasMultiplier;
        bool isConfigured;
    }

    struct PoolDynamicConfig {
        bool enabled;
        bool pausedDynamicFees;
        bool pausedAntiBot;
        bool pausedEmergencyFees;
        uint16 volLowThreshold;
        uint16 volHighThreshold;
        uint16 volExtremeThreshold;
        uint16 volLowMultiplier;
        uint16 volNormalMultiplier;
        uint16 volHighMultiplier;
        uint16 volExtremeMultiplier;
        uint16 volumeVeryLowRatio;
        uint16 volumeLowRatio;
        uint16 volumeHighRatio;
        uint16 volumeVeryHighRatio;
        uint16 volumeVeryLowMultiplier;
        uint16 volumeLowMultiplier;
        uint16 volumeNormalMultiplier;
        uint16 volumeHighMultiplier;
        uint16 volumeVeryHighMultiplier;
        uint16 reversalTier1Ticks; // 0 = REVERSAL_TIER1_TICKS
    }

    struct PendingReversalThreshold {
        uint16 ticks;
        uint64 effectiveAt;
    }

    /// @dev sqrtPriceX96 is the time-weighted average price since the previous snapshot, so a
    ///      price held for one second barely moves it (the first snapshot holds the spot price).
    struct PriceSnapshot {
        uint160 sqrtPriceX96;
        uint256 timestamp;
    }

    /// @dev Sum of sqrtPriceX96 x seconds (wraps at 2^216; only differences are used).
    struct PriceAccumulator {
        uint216 cumulative;
        uint40 lastTime;
    }

    struct VolumeData {
        uint256 currentHourVolume;
        uint256 hourlyVolumes24h;
        uint256 lastHourTimestamp;
        uint8 hoursRecorded;
        /// @dev Volume of the hour before the current one; it fades out of the 60-minute window.
        uint256 previousHourVolume;
    }

    mapping(uint256 => NetworkConfig) public networkConfigs;
    mapping(PoolId => PoolDynamicConfig) public dynamicConfigs;
    mapping(PoolId => mapping(address => uint256)) public lastSwapTimestamp;
    /// @notice Emergency mode, kept apart from the per-feature pauses so ending it
    ///         restores the pool exactly as it was. See activateEmergencyMode.
    mapping(PoolId => bool) public emergencyMode;
    mapping(PoolId => PriceSnapshot[]) public priceHistory;
    mapping(PoolId => PriceAccumulator) internal priceAccumulator;
    mapping(PoolId => uint256) internal snapshotCumulative; // accumulator at the last snapshot
    mapping(PoolId => VolumeData) public poolVolumes;
    /// @dev Packed window. Slot 0: entries of age 0-2 (72 bits each). Slot 1: entries of
    ///      age 3-5, validity mask at bit 216, bucket of age 0 at bit 222.
    mapping(PoolId => uint256[2]) internal reversalWindow;
    /// @notice Routers whose msgSender() names the swapper for the cooldown (instead of tx.origin,
    ///         which is shared by every user of an ERC-4337 bundler or a relayer).
    mapping(address => bool) public trustedRouter;
    mapping(PoolId => PendingReversalThreshold) public pendingReversalThreshold;

    // Hook fees (exact-input and exact-output) stay as PoolManager ERC6909 claims until redemption;
    // withdrawHookFees / withdrawNative only recover tokens or ETH sent to the hook directly.
    mapping(address => uint256) public accruedInputClaimFees;
    bytes32 private pendingClaimRedemption;

    uint256 public lastGasPriceCheck;
    uint256 public currentGasPrice;

    /// @param finalFee F after adding the surcharges and applying the cap.
    event PenaltyFeeApplied(PoolId indexed poolId, address indexed user, uint24 finalFee);
    event HookFeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event NativeFeesWithdrawn(address indexed to, uint256 amount);
    event InputClaimFeeAccrued(PoolId indexed poolId, address indexed token, uint256 amount);
    event InputClaimFeeWithdrawn(address indexed token, address indexed to, uint256 amount);
    event PoolDynamicConfigInitialized(PoolId indexed poolId);
    /// @notice One per swap. finalFee is F; lpFee and hookFeePpm are what is charged
    ///         (lpFee + hookFeePpm = total for the swapper).
    event FeeCalculated(PoolId indexed poolId, address indexed user, uint24 baseFee, uint24 finalFee, uint24 lpFee, uint256 hookFeePpm, uint256 gasPrice, string gasLevel, bool penaltyApplied, string strategy);
    /// @dev Both values are F; cappedFee is MAX_FINAL_FEE.
    event CircuitBreakerTriggered(PoolId indexed poolId, uint24 attemptedFee, uint24 cappedFee);
    event NetworkConfigUpdated(uint256 indexed chainId);
    event PoolDynamicFeesPaused(PoolId indexed poolId);
    event PoolDynamicFeesUnpaused(PoolId indexed poolId);
    event PoolAntiBotPaused(PoolId indexed poolId);
    event PoolAntiBotUnpaused(PoolId indexed poolId);
    event EmergencyModeActivated(PoolId indexed poolId);
    event EmergencyModeDeactivated(PoolId indexed poolId);
    event PoolEmergencyFeesPaused(PoolId indexed poolId);
    event PoolEmergencyFeesUnpaused(PoolId indexed poolId);
    event ReversalThresholdScheduled(PoolId indexed poolId, uint16 ticks, uint64 effectiveAt);
    event ReversalThresholdCancelled(PoolId indexed poolId);
    event ReversalThresholdSet(PoolId indexed poolId, uint16 ticks);
    event ReversalPenaltyApplied(PoolId indexed poolId, address indexed user, uint256 displacementTicks, uint24 penaltyFee);
    event MinRangeWidthSet(uint16 ticks);
    event TrustedRouterSet(address indexed router, bool trusted);

    constructor(IPoolManager _poolManager, address admin) BaseHook(_poolManager) {
        require(admin != address(0), "Invalid admin");
        require(address(_poolManager) != address(0), "Invalid pool manager");

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(FEE_MANAGER_ROLE, admin);
        _grantRole(HOOK_FEE_MANAGER_ROLE, admin);
        _grantRole(PAUSE_MANAGER_ROLE, admin);

        _configureNetwork();
        _configureRouters();
    }

    /// @dev Uniswap Universal Router versions of each listed chain, all checked on chain to point at
    ///      that chain's v4 PoolManager and to expose msgSender(). Admin can add more later.
    function _configureRouters() internal {
        uint256 chainId = block.chainid;
        if (chainId == 1) {
            _trustRouter(0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af);
            _trustRouter(0x4C82D1fBFe28C977cBB58D8C7FF8FCF9F70a2cCA);
            _trustRouter(0x23617e59A5925b2A4Bf75d73ff6711cD0b29De85);
            _trustRouter(0xab863E752Bf67D8DCDD929EaAe9Be9dc83Fb3BbB);
        } else if (chainId == 10) {
            _trustRouter(0x851116D9223fabED8E56C0E6b8Ad0c31d98B3507);
            _trustRouter(0x8B844f885672f333Bc0042cB669255f93a4C1E6b);
            _trustRouter(0xC09255D86DB563cBc11C2fCf4a0C512e160111B4);
        } else if (chainId == 56 || chainId == 137) {
            if (chainId == 56) _trustRouter(0x1906c1d672b88cD1B9aC7593301cA990F94Eae07);
            else _trustRouter(0x1095692A6237d83C6a72F3F5eFEdb9A670C49223);
            _trustRouter(0x8B844f885672f333Bc0042cB669255f93a4C1E6b);
            _trustRouter(0xDc264714F68d84CF29BC605589405E78bDBE7C9f);
        } else if (chainId == 130) {
            _trustRouter(0xEf740bf23aCaE26f6492B10de645D6B98dC8Eaf3);
            _trustRouter(0xFdf682F51FE81Aa4898F0AE2163d8A55c127fbC7);
            _trustRouter(0xD1b797D92d87B688193A2B976eFc8D577D204343);
        } else if (chainId == 8453) {
            _trustRouter(0x6fF5693b99212Da76ad316178A184AB56D299b43);
            _trustRouter(0xFdf682F51FE81Aa4898F0AE2163d8A55c127fbC7);
            _trustRouter(0xd6145b2D3F379919E8CdEda7B97e37c4b2Ca9c40);
            _trustRouter(0xBE2257d1aAfBE6B73F67A9ac971C2F0B344Bb3c5);
        } else if (chainId == 42161) {
            _trustRouter(0xA51afAFe0263b40EdaEf0Df8781eA9aa03E381a3);
            _trustRouter(0x8B844f885672f333Bc0042cB669255f93a4C1E6b);
            _trustRouter(0x2d01411773c8C24805306E89A41F7855C3c4Fe65);
        } else if (chainId == 59144) {
            _trustRouter(0x661E93cca42AfacB172121EF892830cA3b70F08d);
            _trustRouter(0xBA548cE7A95f87Bc66a0C7c6eAB1e428735F8b57);
            _trustRouter(0xDc264714F68d84CF29BC605589405E78bDBE7C9f);
        } else if (chainId == 4663) {
            _trustRouter(0x8876789976dEcBfCbBbe364623C63652db8C0904);
            _trustRouter(0x204FAca1764B154221e35c0d20aBb3c525710498);
        }
    }

    function _trustRouter(address router) private {
        trustedRouter[router] = true;
        emit TrustedRouterSet(router, true);
    }

    /// @dev Who the cooldown applies to. Through a trusted router: its msgSender() when that is
    ///      tx.origin itself (an EOA calling the router), else the pair (msgSender, tx.origin), so
    ///      users of one bundler (different accounts) and of one aggregator contract (different
    ///      tx.origin) stay apart. To quote that pair, pass
    ///      address(uint160(uint256(keccak256(abi.encode(account, origin))))). Anything else:
    ///      tx.origin. The router is asked with a gas cap and its answer is checked, so a faulty
    ///      router falls back to tx.origin instead of blocking swaps.
    function _swapper(address sender) internal view returns (address) {
        if (trustedRouter[sender]) {
            (bool ok, bytes memory ret) =
                sender.staticcall{gas: 10_000}(abi.encodeWithSelector(IMsgSender.msgSender.selector));
            if (ok && ret.length == 32) {
                uint256 account = abi.decode(ret, (uint256));
                if (account == uint160(tx.origin)) return tx.origin;
                if (account != 0 && account >> 160 == 0) {
                    return address(uint160(uint256(keccak256(abi.encode(account, tx.origin)))));
                }
            }
        }
        return tx.origin;
    }

    /// @notice Allows contract to receive native tokens (ETH/BNB)
    receive() external payable {}

    function _configureNetwork() internal {
        uint256 chainId = block.chainid;

        // Multipliers aligned with max dynamic fees (vol 4x * volume 1.4x = 5.6x)
        // High: 5.6x (56000), Very High: 6.5x (65000), Extreme: 7.5x (75000)

        if (chainId == 56) {
            // BSC Mainnet
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 1.5 gwei,
                highGasThreshold: 3 gwei,
                veryHighGasThreshold: 8 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 42161 || chainId == 130 || chainId == 4663) {
            // Arbitrum, Unichain, Robinhood Chain
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 0.5 gwei,
                highGasThreshold: 1 gwei,
                veryHighGasThreshold: 3 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 8453) {
            // Base
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 0.8 gwei,
                highGasThreshold: 2 gwei,
                veryHighGasThreshold: 5 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 10) {
            // Optimism
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 0.3 gwei,
                highGasThreshold: 1 gwei,
                veryHighGasThreshold: 3 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 137) {
            // Polygon
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 50 gwei,
                highGasThreshold: 100 gwei,
                veryHighGasThreshold: 200 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 1) {
            // Ethereum Mainnet
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 7 gwei,
                highGasThreshold: 12 gwei,
                veryHighGasThreshold: 20 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else if (chainId == 59144) {
            // Linea: Arbitrum thresholds x2
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 1 gwei,
                highGasThreshold: 2 gwei,
                veryHighGasThreshold: 6 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: true
            });
        } else {
            // Unknown network: gas tiers stay off (normal gas) until the admin sets thresholds.
            networkConfigs[chainId] = NetworkConfig({
                normalGasThreshold: 5 gwei,
                highGasThreshold: 10 gwei,
                veryHighGasThreshold: 20 gwei,
                highGasMultiplier: 56000,
                veryHighGasMultiplier: 65000,
                extremeGasMultiplier: 75000,
                isConfigured: false
            });
        }
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: true,
            afterRemoveLiquidityReturnDelta: true
        });
    }

    /// @notice Auto-initialize dynamic config when pool is created
    function _afterInitialize(address, PoolKey calldata key, uint160, int24) internal override returns (bytes4) {
        // Static LP fee pools ignore the override, so the fee caps would not hold.
        require(LPFeeLibrary.isDynamicFee(key.fee), "Dynamic LP fee required");
        PoolId poolId = key.toId();
        // The creator operates the pool's base fee; the sender is the PositionManager or router.
        BVCCFeeGovernance.recordOperator(poolId, tx.origin);

        dynamicConfigs[poolId] = PoolDynamicConfig({
            enabled: true,
            pausedDynamicFees: false,
            pausedAntiBot: false,
            pausedEmergencyFees: false,
            volLowThreshold: 30,
            volHighThreshold: 100,
            volExtremeThreshold: 200,
            volLowMultiplier: 8000,
            volNormalMultiplier: 10000,
            volHighMultiplier: 20000,
            volExtremeMultiplier: 40000,
            volumeVeryLowRatio: 5000,
            volumeLowRatio: 8000,
            volumeHighRatio: 15000,
            volumeVeryHighRatio: 30000,
            volumeVeryLowMultiplier: 8000,
            volumeLowMultiplier: 9000,
            volumeNormalMultiplier: 10000,
            volumeHighMultiplier: 12000,
            volumeVeryHighMultiplier: 14000,
            reversalTier1Ticks: 0
        });

        emit PoolDynamicConfigInitialized(poolId);

        return IHooks.afterInitialize.selector;
    }

    // ============ FEE RULE ============

    /// @dev Gas level: 0 normal, 1 high, 2 very high, 3 extreme. A chain that is not configured
    ///      (not in the built-in list and no thresholds set by the admin, or a chain id changed
    ///      by a fork) counts as normal gas, never as fee 0.
    function _gasLevel(NetworkConfig memory n) internal view returns (uint8) {
        if (!n.isConfigured || n.highGasMultiplier == 0) return 0;
        uint256 g = tx.gasprice;
        if (g <= n.normalGasThreshold) return 0;
        if (g <= n.highGasThreshold) return 1;
        if (g <= n.veryHighGasThreshold) return 2;
        return 3;
    }

    function _levelName(uint8 level) internal pure returns (string memory) {
        return level == 0 ? "NORMAL" : level == 1 ? "HIGH" : level == 2 ? "VERY_HIGH" : "EXTREME";
    }

    /// @dev F before surcharges, by the single rule min(X, base + 2 %). X is the dynamic fee at
    ///      normal gas, or while the gas surcharge is paused (the base if dynamics are off), and
    ///      base x gas multiplier at high gas. Dynamics are not computed at high gas: the gas
    ///      multipliers are at least x5.6, the largest dynamic multiplier, so they never charge less.
    function _ruleFee(PoolId poolId, uint24 baseFee)
        internal
        view
        returns (uint24 fee, uint8 level, bool dynamicActive)
    {
        PoolDynamicConfig memory config = _effectiveConfig(poolId);
        NetworkConfig memory n = networkConfigs[block.chainid];
        level = _gasLevel(n);
        uint256 x = baseFee;
        if (level == 0 || config.pausedEmergencyFees) {
            dynamicActive = config.enabled && !config.pausedDynamicFees;
            if (dynamicActive) x = _calculateDynamicFee(poolId, baseFee);
        } else {
            uint256 mult =
                level == 1 ? n.highGasMultiplier : level == 2 ? n.veryHighGasMultiplier : n.extremeGasMultiplier;
            x = (uint256(baseFee) * mult) / 10000;
        }
        uint256 cap = uint256(baseFee) + RULE_MARGIN;
        if (x > cap) x = cap;
        if (x > MAX_FINAL_FEE) x = MAX_FINAL_FEE;
        fee = uint24(x);
    }

    function _calculateDynamicFee(PoolId poolId, uint24 baseFee) internal view returns (uint24) {
        PoolDynamicConfig memory config = dynamicConfigs[poolId];

        uint16 volMultiplier = _calculateVolatilityMultiplier(poolId, config);
        uint16 volumeMultiplier = _calculateVolumeMultiplier(poolId, config);

        uint256 totalMultiplier = (uint256(volMultiplier) * uint256(volumeMultiplier)) / 10000;
        // Capped by the single rule in _ruleFee.
        return uint24((uint256(baseFee) * totalMultiplier) / 10000);
    }

    function _calculateVolatilityMultiplier(PoolId poolId, PoolDynamicConfig memory config) internal view returns (uint16) {
        PriceSnapshot[] memory snapshots = priceHistory[poolId];
        uint160 currentPrice = _getCurrentPrice(poolId);
        if (snapshots.length == 0) return config.volNormalMultiplier;

        // The largest move against any snapshot: a new snapshot at the moved price (e.g. from a
        // dust swap) cannot hide a move that an older snapshot still shows.
        uint256 volatility;
        for (uint256 i; i < snapshots.length; ++i) {
            uint256 v = _agedVolatility(currentPrice, snapshots[i]);
            if (v > volatility) volatility = v;
        }

        if (volatility < config.volLowThreshold) {
            return config.volLowMultiplier;
        } else if (volatility < config.volHighThreshold) {
            return config.volNormalMultiplier;
        } else if (volatility < config.volExtremeThreshold) {
            return config.volHighMultiplier;
        } else {
            return config.volExtremeMultiplier;
        }
    }

    /// @dev The multiplier gains strength with each closed hour and acts in full from
    ///      MIN_VOLUME_HOURS, so it never jumps from x1 to its full value at once.
    function _calculateVolumeMultiplier(PoolId poolId, PoolDynamicConfig memory config) internal view returns (uint16) {
        VolumeData memory volumeData = _rolledVolume(poolVolumes[poolId]);
        uint256 normal = config.volumeNormalMultiplier;
        if (volumeData.lastHourTimestamp == 0) return uint16(normal); // no swap yet

        // Decreases act at once (a quiet pool is cheap); increases gain strength 1/6 per
        // closed hour up to the sixth, so a pool starting (or starting over) cannot jump.
        uint256 closed = volumeData.hoursRecorded;
        uint256 full = _fullVolumeMultiplier(volumeData, config);
        if (full <= normal || closed >= MIN_VOLUME_HOURS) return uint16(full);
        return uint16(normal + ((full - normal) * closed) / MIN_VOLUME_HOURS);
    }

    /// @dev Multiplier for the last 60 minutes against the average of the closed hours.
    ///      Call on a rolled state with at least one closed hour.
    function _fullVolumeMultiplier(VolumeData memory volumeData, PoolDynamicConfig memory config)
        internal
        view
        returns (uint16)
    {
        uint256 hrs = volumeData.hoursRecorded;
        uint256 avg24h = hrs == 0 ? 0 : volumeData.hourlyVolumes24h / hrs;
        uint256 recent = _recentVolume(volumeData);

        // A day with no volume: calm if nothing traded in the last 60 min either.
        if (avg24h == 0) {
            return recent == 0 ? config.volumeVeryLowMultiplier : config.volumeNormalMultiplier;
        }

        uint256 volumeRatio = (recent * 10000) / avg24h;

        if (volumeRatio < config.volumeVeryLowRatio) {
            return config.volumeVeryLowMultiplier;
        } else if (volumeRatio < config.volumeLowRatio) {
            return config.volumeLowMultiplier;
        } else if (volumeRatio < config.volumeHighRatio) {
            return config.volumeNormalMultiplier;
        } else if (volumeRatio < config.volumeVeryHighRatio) {
            return config.volumeHighMultiplier;
        } else {
            return config.volumeVeryHighMultiplier;
        }
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        address user = _swapper(sender);
        PoolId poolId = key.toId();

        uint24 baseFee = BVCCFeeGovernance.baseFeeOf(poolId);
        (uint24 finalFee, uint8 level,) = _ruleFee(poolId, baseFee);
        // Snapshots in every pool and on every swap (also at high gas and in emergency), so an
        // old snapshot always means no swap since: price moves only through swaps.
        _updatePriceSnapshotIfNeeded(poolId);
        if (block.timestamp - lastGasPriceCheck >= 60) {
            currentGasPrice = tx.gasprice;
            lastGasPriceCheck = block.timestamp;
        }

        PoolDynamicConfig memory config = _effectiveConfig(poolId);
        bool penaltyApplied = false;

        // Anchors are recorded even while anti-bot is paused, so unpausing never uses stale ticks.
        (, int24 currentTick,,) = poolManager.getSlot0(poolId);
        uint256 w0 = reversalWindow[poolId][0];
        uint256 w1 = reversalWindow[poolId][1];
        (uint256 n0, uint256 n1) = _rollWindow(w0, w1, currentTick);
        if (n0 != w0) reversalWindow[poolId][0] = n0;
        if (n1 != w1) reversalWindow[poolId][1] = n1;

        if (!config.pausedAntiBot) {
            uint256 penalties;
            if (block.timestamp - lastSwapTimestamp[poolId][user] < COOLDOWN_SECONDS) {
                penalties = REPEAT_PENALTY_FEE;
                penaltyApplied = true;
            }

            (uint24 reversalFee, uint256 displacement) =
                _reversalPenalty(n0, n1, currentTick, params.zeroForOne, _tier1Ticks(config));
            if (reversalFee > 0) {
                penalties += reversalFee;
                penaltyApplied = true;
                emit ReversalPenaltyApplied(poolId, user, displacement, reversalFee);
            }

            if (penaltyApplied) {
                uint256 feeWithPenalty = uint256(finalFee) + penalties;
                if (feeWithPenalty > MAX_FINAL_FEE) {
                    emit CircuitBreakerTriggered(poolId, uint24(feeWithPenalty), MAX_FINAL_FEE);
                    feeWithPenalty = MAX_FINAL_FEE;
                }
                finalFee = uint24(feeWithPenalty);
                emit PenaltyFeeApplied(poolId, user, finalFee);
            }
        }

        LPFeeLibrary.validate(finalFee);

        lastSwapTimestamp[poolId][user] = block.timestamp;

        uint24 lpFee = uint24((uint256(finalFee) * LP_KEEPS_NUM) / LP_KEEPS_DEN);
        uint256 hookPpm = hookFeePpm(finalFee);
        // afterSwap prices the hook fee from the same F; LAUNCH_TAG means no hook fee.
        uint256 tvalue = finalFee;
        uint24 launch = _launchFee(poolId, lpFee + hookPpm);
        if (launch != 0) {
            (lpFee, hookPpm, tvalue) = (launch, 0, LAUNCH_TAG);
        }
        emit FeeCalculated(
            poolId, user, baseFee, finalFee, lpFee, hookPpm, tx.gasprice, _levelName(level), penaltyApplied, ""
        );

        bytes32 tslot = FINAL_FEE_TSLOT;
        assembly ("memory-safe") {
            tstore(tslot, tvalue)
        }

        uint24 overriddenFee = lpFee | LPFeeLibrary.OVERRIDE_FEE_FLAG;

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, overriddenFee);
    }

    /// @notice Surcharge for a reversal of `displacementTicks` with the default tier-1 threshold.
    function reversalPenaltyForDisplacement(uint256 displacementTicks) public pure returns (uint24) {
        return _penaltyForDisplacement(displacementTicks, REVERSAL_TIER1_TICKS);
    }

    function _penaltyForDisplacement(uint256 displacementTicks, uint256 tier1Ticks) internal pure returns (uint24) {
        if (displacementTicks > REVERSAL_TIER2_TICKS) return REVERSAL_TIER2_FEE;
        if (displacementTicks >= tier1Ticks) return REVERSAL_TIER1_FEE;
        return 0;
    }

    function _tier1Ticks(PoolDynamicConfig memory config) internal pure returns (uint256) {
        return config.reversalTier1Ticks == 0 ? REVERSAL_TIER1_TICKS : config.reversalTier1Ticks;
    }

    /// @notice Tier-1 reversal threshold in force for a pool.
    function getReversalTier1Ticks(PoolKey calldata key) external view returns (uint256) {
        return _tier1Ticks(dynamicConfigs[key.toId()]);
    }

    /// @notice Schedule a new tier-1 threshold (100-1,000 ticks); admin applies it after 6 h via executeReversalThreshold.
    function scheduleReversalThreshold(PoolKey calldata key, uint16 ticks) external onlyRole(FEE_MANAGER_ROLE) {
        require(ticks >= MIN_REVERSAL_TIER1_TICKS && ticks <= MAX_REVERSAL_TIER1_TICKS, "Threshold out of range");
        PoolId poolId = key.toId();
        uint64 effectiveAt = uint64(block.timestamp + REVERSAL_THRESHOLD_DELAY);
        pendingReversalThreshold[poolId] = PendingReversalThreshold(ticks, effectiveAt);
        emit ReversalThresholdScheduled(poolId, ticks, effectiveAt);
    }

    function cancelReversalThreshold(PoolKey calldata key) external onlyRole(FEE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        require(pendingReversalThreshold[poolId].effectiveAt != 0, "Nothing pending");
        delete pendingReversalThreshold[poolId];
        emit ReversalThresholdCancelled(poolId);
    }

    /// @notice Admin applies a scheduled threshold once its delay has passed.
    function executeReversalThreshold(PoolKey calldata key) external onlyRole(FEE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        PendingReversalThreshold memory pending = pendingReversalThreshold[poolId];
        require(pending.effectiveAt != 0, "Nothing pending");
        require(block.timestamp >= pending.effectiveAt, "Delay not elapsed");
        delete pendingReversalThreshold[poolId];
        dynamicConfigs[poolId].reversalTier1Ticks = pending.ticks;
        emit ReversalThresholdSet(poolId, pending.ticks);
    }

    // ============ LIQUIDITY RULES ============
    // Minimum range width and anti-JIT window. The logic and its state live in
    // BVCCLiquidityGuard (ERC-7201 slot) and run in this contract through DELEGATECALL.

    /// @notice Minimum range width for new liquidity (100-2,000 ticks), rounded up to the tick spacing.
    function setMinRangeWidth(uint16 ticks) external onlyRole(FEE_MANAGER_ROLE) {
        require(ticks >= 100 && ticks <= 2_000, "Width out of range");
        BVCCLiquidityGuard.setMinWidthTicks(ticks);
        emit MinRangeWidthSet(ticks);
    }

    function minRangeWidthTicks() external view returns (uint16) {
        return BVCCLiquidityGuard.minWidthTicks();
    }

    /// @notice Anti-JIT window of a position. For PositionManager positions, owner is the
    ///         PositionManager and salt is bytes32(tokenId).
    /// @return windowEndsAt When liquidity can be removed with no penalty (0 if none was ever added).
    /// @return debt0 Fees already paid inside the current window (0 once it has ended). Removing
    ///         before windowEndsAt pays (debt + uncollected fees) x time left / 30 min and clears
    ///         the debt, even if only part of the liquidity is removed. The removal reverts if the
    ///         principal withdrawn in a token is below the penalty in that token.
    /// @return debt1 Same, in token1.
    function getLiquidityWindow(PoolId poolId, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        external
        view
        returns (uint256 windowEndsAt, uint256 debt0, uint256 debt1)
    {
        BVCCLiquidityGuard.JitPosition memory p =
            BVCCLiquidityGuard.position(poolId, Position.calculatePositionKey(owner, tickLower, tickUpper, salt));
        if (p.lastAddedAt == 0) return (0, 0, 0);
        windowEndsAt = uint256(p.lastAddedAt) + BVCCLiquidityGuard.WINDOW;
        if (block.timestamp < windowEndsAt) (debt0, debt1) = (p.debt0, p.debt1);
    }

    // BaseHook has already checked that the caller is the PoolManager.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        override
        returns (bytes4 selector)
    {
        _forwardTo(address(BVCCLiquidityGuard), BVCCLiquidityGuard.beforeAddLiquidity.selector);
    }

    function _afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4 selector, BalanceDelta hookDelta) {
        _forwardTo(address(BVCCLiquidityGuard), BVCCLiquidityGuard.afterAddLiquidity.selector);
    }

    function _afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4 selector, BalanceDelta hookDelta) {
        _forwardTo(address(BVCCLiquidityGuard), BVCCLiquidityGuard.afterRemoveLiquidity.selector);
    }

    /// @dev Delegatecalls a library (BVCCLiquidityGuard or BVCCFeeGovernance) with this call's
    ///      arguments under the library's selector and ends the external call with its return
    ///      data (or its revert). Never returns, so callers' named return values are never used.
    function _forwardTo(address guard, bytes4 guardSelector) private {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, 0, calldatasize())
            mstore(ptr, or(and(mload(ptr), not(shl(224, 0xffffffff))), guardSelector))
            let ok := delegatecall(gas(), guard, ptr, calldatasize(), 0, 0)
            returndatacopy(ptr, 0, returndatasize())
            if iszero(ok) { revert(ptr, returndatasize()) }
            return(ptr, returndatasize())
        }
    }

    /// @dev Ages the window to the current 12-second bucket, records `currentTick` as this
    ///      bucket's anchor if it is the first swap in it, and widens this bucket's low/high
    ///      with it. The tick after a swap is the tick before the next one, so every reached
    ///      tick is seen.
    function _rollWindow(uint256 s0, uint256 s1, int24 currentTick) internal view returns (uint256, uint256) {
        uint256 valid = (s1 >> WINDOW_VALID_SHIFT) & MASK_VALID;
        uint256 lastBucket = s1 >> WINDOW_BUCKET_SHIFT;
        uint256 bucket = block.timestamp / REVERSAL_BUCKET_SECONDS;
        uint256 t = uint256(uint24(currentTick));

        if (valid != 0 && lastBucket == bucket) {
            if (currentTick < int24(uint24(s0 >> 24))) {
                s0 = (s0 & ~(MASK_TICK << 24)) | (t << 24);
            } else if (currentTick > int24(uint24(s0 >> 48))) {
                s0 = (s0 & ~(MASK_TICK << 48)) | (t << 48);
            }
            return (s0, s1);
        }

        uint256 e0 = s0 & MASK_SLOT0;
        uint256 e1 = s1 & MASK_SLOT1;
        if (valid == 0 || bucket < lastBucket || bucket - lastBucket >= REVERSAL_WINDOW_BUCKETS) {
            e0 = 0;
            e1 = 0;
            valid = 0;
        } else {
            // Shift every entry `age` buckets older across the two words.
            uint256 age = bucket - lastBucket;
            uint256 bits = ENTRY_BITS * age;
            uint256 carry = bits <= 216 ? e0 >> (216 - bits) : e0 << (bits - 216);
            e1 = ((e1 << bits) | carry) & MASK_SLOT1;
            e0 = (e0 << bits) & MASK_SLOT0;
            valid = (valid << age) & MASK_VALID;
        }

        e0 |= t | (t << 24) | (t << 48);
        valid |= 1;
        return (e0, e1 | (valid << WINDOW_VALID_SHIFT) | (bucket << WINDOW_BUCKET_SHIFT));
    }

    /// @dev For every live anchor this swap moves back toward, the farthest the price went
    ///      from it on that side since its bucket. Returns the surcharge for the largest one.
    function _reversalPenalty(uint256 s0, uint256 s1, int24 currentTick, bool zeroForOne, uint256 tier1Ticks)
        internal
        pure
        returns (uint24, uint256)
    {
        uint256 valid = (s1 >> WINDOW_VALID_SHIFT) & MASK_VALID;
        uint256 maxDisplacement;
        int24 runLow = type(int24).max;
        int24 runHigh = type(int24).min;
        for (uint256 age; age < REVERSAL_WINDOW_BUCKETS; ++age) {
            if (valid & (uint256(1) << age) == 0) continue;
            uint256 e = age < 3 ? s0 >> (ENTRY_BITS * age) : s1 >> (ENTRY_BITS * (age - 3));
            int24 anchor = int24(uint24(e));
            int24 low = int24(uint24(e >> 24));
            int24 high = int24(uint24(e >> 48));
            // Extremes over this anchor's bucket and every later bucket.
            if (low < runLow) runLow = low;
            if (high > runHigh) runHigh = high;
            uint256 displacement;
            // zeroForOne lowers the tick: it moves back toward anchors below the current tick.
            if (zeroForOne && currentTick > anchor) {
                displacement = uint256(int256(runHigh) - int256(anchor));
            } else if (!zeroForOne && currentTick < anchor) {
                displacement = uint256(int256(anchor) - int256(runLow));
            }
            if (displacement > maxDisplacement) maxDisplacement = displacement;
        }
        return (_penaltyForDisplacement(maxDisplacement, tier1Ticks), maxDisplacement);
    }

    /// @notice Reversal surcharge a swap in `zeroForOne` direction would pay now (before cap).
    function previewReversalPenalty(PoolKey calldata key, bool zeroForOne) external view returns (uint24 penaltyFee, uint256 displacementTicks) {
        PoolId poolId = key.toId();
        PoolDynamicConfig memory config = _effectiveConfig(poolId);
        if (config.pausedAntiBot) return (0, 0);
        (, int24 currentTick,,) = poolManager.getSlot0(poolId);
        (uint256 n0, uint256 n1) = _rollWindow(reversalWindow[poolId][0], reversalWindow[poolId][1], currentTick);
        return _reversalPenalty(n0, n1, currentTick, zeroForOne, _tier1Ticks(config));
    }

    /// @notice Hook fee in ppm for a final LP fee F: max(20 % of F, 0.025 %).
    function hookFeePpm(uint24 finalFee) public pure returns (uint256) {
        uint256 share = uint256(finalFee) / HOOK_FEE_SHARE_DIVISOR;
        return share > MIN_HOOK_FEE_PPM ? share : MIN_HOOK_FEE_PPM;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();
        uint256 finalFee;
        bytes32 tslot = FINAL_FEE_TSLOT;
        assembly ("memory-safe") {
            finalFee := tload(tslot)
            tstore(tslot, 0)
        }
        // The hook fee is always charged (it cannot be paused), like the base fee.
        bool outputIsToken0 = params.zeroForOne ? false : true;
        int256 outputAmount = outputIsToken0 ? delta.amount0() : delta.amount1();

        // Every swap counts, always in token0 units so both directions share one unit.
        int256 amount0 = delta.amount0();
        _updateVolumeTracking(poolId, uint256(amount0 < 0 ? -amount0 : amount0));

        if (outputAmount <= 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        bool isExactIn = params.amountSpecified < 0;
        bool inputIsToken0 = params.zeroForOne;
        int256 inputDelta = inputIsToken0 ? delta.amount0() : delta.amount1();
        if (!isExactIn) require(inputDelta < 0, "No input owed");

        // Exact-input charges on output; exact-output charges on the real input.
        uint256 feeBasis = isExactIn ? uint256(outputAmount) : uint256(-inputDelta);
        uint256 feeAmount = finalFee == LAUNCH_TAG ? 0 : (feeBasis * hookFeePpm(uint24(finalFee))) / PPM;

        if (feeAmount == 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        require(feeAmount <= ((uint256(1) << 127) - 1), "fee too large");

        // Both modes keep the fee as a PoolManager ERC6909 claim instead of a token transfer,
        // so a token that blocks, pauses or limits transfers to the hook cannot make swaps revert.
        // The mint's negative hook delta nets against the positive afterSwap return delta.
        Currency feeCurrency = (isExactIn ? outputIsToken0 : inputIsToken0) ? key.currency0 : key.currency1;
        poolManager.mint(address(this), feeCurrency.toId(), feeAmount);
        address token = Currency.unwrap(feeCurrency);
        accruedInputClaimFees[token] += feeAmount;
        emit InputClaimFeeAccrued(poolId, token, feeAmount);

        return (BaseHook.afterSwap.selector, int128(int256(feeAmount)));
    }

    function _getCurrentPrice(PoolId poolId) internal view returns (uint160) {
        (uint160 sqrtPriceX96, , , ) = poolManager.getSlot0(poolId);
        return sqrtPriceX96;
    }

    /// @dev Price move since a snapshot, weighted by the snapshot's age: full up to 1 h, fading
    ///      linearly to 0 at 2 h. A quiet pool is priced as calm; a recent move counts in full.
    function _agedVolatility(uint160 currentPrice, PriceSnapshot memory s) internal view returns (uint256) {
        uint256 age = block.timestamp - s.timestamp;
        if (age >= 2 * HOUR_SECONDS) return 0;
        uint256 v = _calculateVolatility(currentPrice, s.sqrtPriceX96);
        return age <= HOUR_SECONDS ? v : (v * (2 * HOUR_SECONDS - age)) / HOUR_SECONDS;
    }

    function _calculateVolatility(uint160 currentPrice, uint160 historicPrice) internal pure returns (uint256) {
        if (historicPrice == 0) return 0;

        uint256 priceDiff = currentPrice > historicPrice ? currentPrice - historicPrice : historicPrice - currentPrice;

        return (priceDiff * 10000) / historicPrice;
    }

    /// @dev Adds the price held since the last swap to the accumulator. Price only changes
    ///      through swaps, so the spot before this swap is the price of that whole period.
    function _accumulatePrice(PoolId poolId, uint160 price) internal returns (uint216 cum) {
        PriceAccumulator memory a = priceAccumulator[poolId];
        cum = a.cumulative;
        if (a.lastTime == block.timestamp) return cum;
        if (a.lastTime != 0) {
            unchecked {
                cum += uint216(uint256(price) * (block.timestamp - a.lastTime));
            }
        }
        priceAccumulator[poolId] = PriceAccumulator(cum, uint40(block.timestamp));
    }

    function _updatePriceSnapshotIfNeeded(PoolId poolId) internal {
        PriceSnapshot[] storage snapshots = priceHistory[poolId];
        uint160 snapPrice = _getCurrentPrice(poolId);
        uint256 n = snapshots.length;
        uint256 sample = snapPrice;
        uint256 elapsed;
        if (n > 0) {
            // Each sample counts at most 25 % (sqrt) per 15 min elapsed away from the last
            // snapshot: a short spike outside the liquidity cannot drag the average, and after
            // a quiet period the next snapshot still reaches the real price at once.
            elapsed = block.timestamp - snapshots[n - 1].timestamp;
            uint256 ref = snapshots[n - 1].sqrtPriceX96;
            uint256 band = (ref * (elapsed < SNAPSHOT_INTERVAL ? SNAPSHOT_INTERVAL : elapsed)) / 3600;
            if (sample > ref + band) sample = ref + band;
            else if (sample + band < ref) sample = ref - band;
        }
        uint216 cum = _accumulatePrice(poolId, uint160(sample));

        if (n > 0) {
            if (elapsed < SNAPSHOT_INTERVAL) return;
            // Average price since the previous snapshot.
            unchecked {
                snapPrice = uint160((cum - uint216(snapshotCumulative[poolId])) / elapsed);
            }
        }
        snapshotCumulative[poolId] = cum;

        if (n >= 4) {
            for (uint256 i = 0; i < 3; i++) {
                snapshots[i] = snapshots[i + 1];
            }
            snapshots[3] = PriceSnapshot({sqrtPriceX96: snapPrice, timestamp: block.timestamp});
        } else {
            snapshots.push(PriceSnapshot({sqrtPriceX96: snapPrice, timestamp: block.timestamp}));
        }
    }

    /// @dev Volume state as of now. Every hour that has ended since lastHourTimestamp is closed:
    ///      the hour in progress with its volume, each later hour with no swap as empty (they
    ///      count in the 24 h average). More than 24 h with no swap starts over with no hours. Hours
    ///      follow a fixed grid from the pool's first swap. At most 24 iterations.
    function _rolledVolume(VolumeData memory v) internal view returns (VolumeData memory) {
        if (v.lastHourTimestamp == 0) return v;
        uint256 hoursPassed = (block.timestamp - v.lastHourTimestamp) / HOUR_SECONDS;
        if (hoursPassed == 0) return v;
        v.previousHourVolume = hoursPassed == 1 ? v.currentHourVolume : 0;
        if (hoursPassed > 24) {
            // Starts over like a new pool, so the next volume ramps up again.
            v.hourlyVolumes24h = 0;
            v.hoursRecorded = 0;
        } else {
            uint256 closing = v.currentHourVolume;
            for (uint256 h; h < hoursPassed; ++h) {
                v.hourlyVolumes24h += closing;
                closing = 0;
                if (v.hoursRecorded < 24) v.hoursRecorded++;
                else v.hourlyVolumes24h = (v.hourlyVolumes24h * 23) / 24;
            }
        }
        v.currentHourVolume = 0;
        v.lastHourTimestamp += hoursPassed * HOUR_SECONDS;
        return v;
    }

    /// @dev Volume of the last 60 minutes: the current hour plus the share of the previous hour
    ///      still inside the window. Call on a rolled state.
    function _recentVolume(VolumeData memory v) internal view returns (uint256) {
        uint256 intoHour = block.timestamp - v.lastHourTimestamp;
        return v.currentHourVolume + (v.previousHourVolume * (HOUR_SECONDS - intoHour)) / HOUR_SECONDS;
    }

    function _updateVolumeTracking(PoolId poolId, uint256 swapAmount) internal {
        // First swap of the pool opens the first hour; do not record an empty hour before it.
        VolumeData memory v = poolVolumes[poolId];
        if (v.lastHourTimestamp == 0) v.lastHourTimestamp = block.timestamp;
        else v = _rolledVolume(v);
        v.currentHourVolume += swapAmount;
        poolVolumes[poolId] = v;
    }

    // ============ FEE MANAGEMENT ============

    // Base fee changes are delayed: 6 h for the admin, 12 h for the pool operator (the pool's
    // creator). Logic and state live in BVCCFeeGovernance; these forward the call unchanged.

    /// @notice Admin (6 h) or the pool's operator (12 h) schedules its base fee: 0.01 %-2 %.
    ///         The admin may schedule 0 to return the pool to the default base fee.
    function scheduleBaseFee(PoolKey calldata, uint24) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.scheduleBaseFee.selector);
    }

    /// @notice Anyone applies a scheduled base fee once its delay has passed.
    function executeBaseFee(PoolKey calldata) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.executeBaseFee.selector);
    }

    function cancelBaseFee(PoolKey calldata) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.cancelBaseFee.selector);
    }

    function scheduleDefaultBaseFee(uint24) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.scheduleDefaultBaseFee.selector);
    }

    function executeDefaultBaseFee() external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.executeDefaultBaseFee.selector);
    }

    function cancelDefaultBaseFee() external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.cancelDefaultBaseFee.selector);
    }

    /// @notice Admin assigns, replaces or removes (address(0)) a pool's operator.
    function setOperator(PoolKey calldata, address) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.setOperator.selector);
    }

    function transferOperator(PoolKey calldata, address) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.transferOperator.selector);
    }

    function acceptOperator(PoolKey calldata) external {
        _forwardTo(address(BVCCFeeGovernance), BVCCFeeGovernance.acceptOperator.selector);
    }

    function getPoolOperator(PoolId poolId) external view returns (address) {
        return BVCCFeeGovernance.operatorOf(poolId);
    }

    function getPendingBaseFee(PoolId poolId) external view returns (BVCCFeeGovernance.Pending memory) {
        return BVCCFeeGovernance.pendingOf(poolId);
    }


    // ============ POOL CONFIG ============


    function setPoolDynamicFeesEnabled(PoolKey calldata key, bool enabled) external onlyRole(FEE_MANAGER_ROLE) {
        if (enabled) require(LPFeeLibrary.isDynamicFee(key.fee), "Dynamic LP fee required");
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].enabled = enabled;
    }

    // ============ PAUSE CONTROLS ============

    function pauseDynamicFees(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedDynamicFees = true;
        emit PoolDynamicFeesPaused(poolId);
    }

    function unpauseDynamicFees(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedDynamicFees = false;
        emit PoolDynamicFeesUnpaused(poolId);
    }

    function pauseAntiBot(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedAntiBot = true;
        emit PoolAntiBotPaused(poolId);
    }

    function unpauseAntiBot(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedAntiBot = false;
        emit PoolAntiBotUnpaused(poolId);
    }

    function pauseEmergencyFees(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedEmergencyFees = true;
        emit PoolEmergencyFeesPaused(poolId);
    }

    function unpauseEmergencyFees(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        dynamicConfigs[poolId].pausedEmergencyFees = false;
        emit PoolEmergencyFeesUnpaused(poolId);
    }

    /// @notice Emergency mode for a pool. The pool keeps working: swaps pay the base fee
    ///         plus the hook fee, with no dynamic fee, no anti-bot surcharges and no high-gas
    ///         emergency fees. Neither the base fee nor the hook fee can be paused.
    /// @dev Only sets emergencyMode; it does not touch `enabled` or the per-feature pauses,
    ///      so deactivateEmergencyMode returns the pool to exactly its previous state.
    ///      Reversal anchors keep being recorded during emergency mode.
    function activateEmergencyMode(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        emergencyMode[poolId] = true;
        emit EmergencyModeActivated(poolId);
    }

    /// @notice Ends emergency mode; the pool returns to the state it had before activation.
    function deactivateEmergencyMode(PoolKey calldata key) external onlyRole(PAUSE_MANAGER_ROLE) {
        PoolId poolId = key.toId();
        emergencyMode[poolId] = false;
        emit EmergencyModeDeactivated(poolId);
    }

    // ============ LAUNCH FEE ============

    /// @dev Launch LP fee now, or 0. It falls to the normal total so the swapper never pays
    ///      less than after the launch. Emergency mode turns it off.
    function _launchFee(PoolId poolId, uint256 normalTotal) internal view returns (uint24) {
        if (emergencyMode[poolId]) return 0;
        return BVCCLiquidityGuard.launchFee(poolId, uint24(normalTotal));
    }

    /// @notice When the pool's launch fee started (first liquidity add); 0 if not yet.
    ///         It runs for 5 minutes from then.
    function getLaunchStart(PoolId poolId) external view returns (uint256) {
        return BVCCLiquidityGuard.launchStart(poolId);
    }

    /// @dev Config as the fee paths see it: emergency mode forces the three pausable features off.
    function _effectiveConfig(PoolId poolId) internal view returns (PoolDynamicConfig memory config) {
        config = dynamicConfigs[poolId];
        if (emergencyMode[poolId]) {
            config.pausedDynamicFees = true;
            config.pausedAntiBot = true;
            config.pausedEmergencyFees = true;
        }
    }

    // ============ NETWORK CONFIG ============

    /// @notice Adds or removes a router whose msgSender() identifies the swapper for the cooldown.
    ///         Only add routers that return the account that called them (Uniswap v4 periphery).
    function setTrustedRouter(address router, bool trusted) external onlyRole(DEFAULT_ADMIN_ROLE) {
        trustedRouter[router] = trusted;
        emit TrustedRouterSet(router, trusted);
    }

    /// @notice Sets this chain's gas thresholds and marks it configured, which turns the gas tiers
    ///         on for a chain outside the built-in list.
    function setNetworkGasThresholds(uint256 normalThreshold, uint256 highThreshold, uint256 veryHighThreshold) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(normalThreshold < highThreshold, "Invalid thresholds");
        require(highThreshold < veryHighThreshold, "Invalid thresholds");

        uint256 chainId = block.chainid;
        NetworkConfig storage config = networkConfigs[chainId];

        config.normalGasThreshold = normalThreshold;
        config.highGasThreshold = highThreshold;
        config.veryHighGasThreshold = veryHighThreshold;
        config.isConfigured = true;

        emit NetworkConfigUpdated(chainId);
    }

    function setEmergencyMultipliers(uint24 highMultiplier, uint24 veryHighMultiplier, uint24 extremeMultiplier) external onlyRole(FEE_MANAGER_ROLE) {
        require(highMultiplier >= MIN_GAS_MULTIPLIER, "Min x5.6");
        require(veryHighMultiplier > highMultiplier, "Must be increasing");
        require(extremeMultiplier > veryHighMultiplier, "Must be increasing");
        require(extremeMultiplier <= 100000, "Max 10x");

        uint256 chainId = block.chainid;
        NetworkConfig storage config = networkConfigs[chainId];

        config.highGasMultiplier = highMultiplier;
        config.veryHighGasMultiplier = veryHighMultiplier;
        config.extremeGasMultiplier = extremeMultiplier;

        emit NetworkConfigUpdated(chainId);
    }

    // ============ WITHDRAWALS ============

    /// @notice Redeem hook fees, held as PoolManager ERC6909 claims (exact-input and exact-output).
    /// @dev Separate unlock: PoolManager pays `to` directly, the hook never holds the tokens.
    function withdrawInputClaimFees(address token, address to, uint256 amount)
        external
        onlyRole(HOOK_FEE_MANAGER_ROLE)
        nonReentrant
    {
        require(to != address(0), "Invalid recipient");
        require(amount > 0, "Zero amount");
        require(accruedInputClaimFees[token] >= amount, "Low accrued claims");

        Currency currency = Currency.wrap(token);
        require(poolManager.balanceOf(address(this), currency.toId()) >= amount, "Low claim balance");

        bytes memory data = abi.encode(currency, to, amount);
        accruedInputClaimFees[token] -= amount;
        pendingClaimRedemption = keccak256(data);
        poolManager.unlock(data);
        delete pendingClaimRedemption;

        emit InputClaimFeeWithdrawn(token, to, amount);
    }

    /// @dev PoolManager can call this only during this hook's authorized redemption unlock.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "Only PoolManager");
        require(pendingClaimRedemption != bytes32(0) && keccak256(data) == pendingClaimRedemption, "Nothing to redeem");

        (Currency currency, address to, uint256 amount) = abi.decode(data, (Currency, address, uint256));
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, to, amount);

        return bytes("");
    }

    function withdrawHookFees(address token, address to, uint256 amount) external onlyRole(HOOK_FEE_MANAGER_ROLE) nonReentrant {
        require(token != address(0), "Use withdrawNative");
        require(to != address(0), "Invalid recipient");
        require(amount > 0, "Zero amount");

        uint256 balance = IERC20(token).balanceOf(address(this));
        require(balance >= amount, "Insufficient balance");

        IERC20(token).safeTransfer(to, amount);
        emit HookFeesWithdrawn(token, to, amount);
    }

    function withdrawNative(address to, uint256 amount) external onlyRole(HOOK_FEE_MANAGER_ROLE) nonReentrant {
        require(to != address(0), "Invalid recipient");
        require(amount > 0, "Zero amount");
        require(address(this).balance >= amount, "Low native balance");

        (bool success, ) = to.call{value: amount}("");
        require(success, "Native transfer failed");

        emit NativeFeesWithdrawn(to, amount);
    }

    // ============ VIEW FUNCTIONS ============

    function getPoolBaseFee(PoolKey calldata key) external view returns (uint24) {
        return BVCCFeeGovernance.baseFeeOf(key.toId());
    }

    /// @notice Full cost of a swap by `user` in `zeroForOne` direction if it ran now.
    /// @return finalFee F, including cooldown and reversal surcharges, after the cap.
    /// @return lpFeePpm Fee the pool charges on the input for LPs (0.9F).
    /// @return hookPpm Hook fee: on the output for exact-input, on the real input for exact-output.
    /// @return totalPpm lpFeePpm + hookPpm, the cost the swapper should quote.
    /// @return cooldownPenalty Cooldown surcharge included in F (0 if none).
    /// @return reversalPenalty Reversal surcharge included in F (0 if none).
    function quoteSwapFee(PoolKey calldata key, address user, bool zeroForOne)
        external
        view
        returns (
            uint24 finalFee,
            uint24 lpFeePpm,
            uint256 hookPpm,
            uint256 totalPpm,
            uint24 cooldownPenalty,
            uint24 reversalPenalty
        )
    {
        PoolId poolId = key.toId();
        (finalFee,,) = _ruleFee(poolId, BVCCFeeGovernance.baseFeeOf(poolId));

        PoolDynamicConfig memory config = _effectiveConfig(poolId);
        if (!config.pausedAntiBot) {
            if (block.timestamp - lastSwapTimestamp[poolId][user] < COOLDOWN_SECONDS) {
                cooldownPenalty = REPEAT_PENALTY_FEE;
            }
            (, int24 currentTick,,) = poolManager.getSlot0(poolId);
            (uint256 n0, uint256 n1) = _rollWindow(reversalWindow[poolId][0], reversalWindow[poolId][1], currentTick);
            (reversalPenalty,) = _reversalPenalty(n0, n1, currentTick, zeroForOne, _tier1Ticks(config));

            uint256 withPenalties = uint256(finalFee) + cooldownPenalty + reversalPenalty;
            if (withPenalties > MAX_FINAL_FEE) withPenalties = MAX_FINAL_FEE;
            finalFee = uint24(withPenalties);
        }

        lpFeePpm = uint24((uint256(finalFee) * LP_KEEPS_NUM) / LP_KEEPS_DEN);
        hookPpm = hookFeePpm(finalFee);
        uint24 launch = _launchFee(poolId, uint256(lpFeePpm) + hookPpm);
        if (launch != 0) (lpFeePpm, hookPpm) = (launch, 0);
        totalPpm = uint256(lpFeePpm) + hookPpm;
    }

    function getPoolStats(PoolKey calldata key) external view returns (uint24 baseFee, bool dynamicEnabled, uint256 volume24h, bool usingPreciseData, uint256 snapshotCount, uint256 currentGas, string memory gasLevel) {
        PoolId poolId = key.toId();
        PoolDynamicConfig memory config = dynamicConfigs[poolId];
        NetworkConfig memory netConfig = networkConfigs[block.chainid];

        baseFee = BVCCFeeGovernance.baseFeeOf(poolId);

        VolumeData memory volumeData = _rolledVolume(poolVolumes[poolId]);
        volume24h = volumeData.hourlyVolumes24h + volumeData.currentHourVolume;

        // v5: no lite mode; true once the volume multiplier acts at full strength.
        usingPreciseData = volumeData.hoursRecorded >= MIN_VOLUME_HOURS;
        snapshotCount = priceHistory[poolId].length;

        currentGas = tx.gasprice;

        gasLevel = _levelName(_gasLevel(netConfig));

        return (baseFee, config.enabled, volume24h, usingPreciseData, snapshotCount, currentGas, gasLevel);
    }

    function getNativeBalance() external view returns (uint256) {
        return address(this).balance;
    }
}
