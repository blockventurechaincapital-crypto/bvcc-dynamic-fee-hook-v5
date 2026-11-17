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
import {BVCCLiquidityGuard} from "./BVCCLiquidityGuard.sol";
import {BVCCFeeGovernance} from "./BVCCFeeGovernance.sol";

/**
 * @title BVCC Dynamic Fee Hook v5
 * @author BlockVenture Chain Capital
 * @notice Advanced anti-bot hook for Uniswap v4 with intelligent fee dynamics
 * @dev Implements dynamic fees based on volatility, volume, and gas conditions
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
    // An anchor is the pool tick before the first swap of each block; anchors live 5 blocks
    // (the current block and the 4 previous ones). A swap that moves the price back toward
    // an anchor pays a surcharge based on the farthest the price went from that anchor since
    // then (not where it is now), so splitting the reversal does not avoid the surcharge.
    uint256 public constant REVERSAL_WINDOW_BLOCKS = 5;
    uint256 public constant REVERSAL_TIER1_TICKS = 300; // default per pool
    uint256 public constant MIN_REVERSAL_TIER1_TICKS = 100; // admin range per pool: 100-1,000
    uint256 public constant MAX_REVERSAL_TIER1_TICKS = 1_000;
    uint256 public constant REVERSAL_THRESHOLD_DELAY = 6 hours;
    uint256 public constant REVERSAL_TIER2_TICKS = 10_000;
    uint24 public constant REVERSAL_TIER1_FEE = 10_000;
    uint24 public constant REVERSAL_TIER2_FEE = 25_000;
    // Window layout (2 slots per pool). Entry = anchor | low << 24 | high << 48 (int24 each),
    // 72 bits; entry `age` is the block (lastBlock - age). Slot 0: ages 0-2. Slot 1: ages 3-4,
    // validity mask at bit 144, lastBlock at bit 160. Invalid entries are always zero.
    uint256 private constant ENTRY_BITS = 72;
    uint256 private constant MASK_SLOT0 = (uint256(1) << 216) - 1;
    uint256 private constant MASK_SLOT1 = (uint256(1) << 144) - 1;
    uint256 private constant MASK_TICK = 0xffffff;
    uint256 private constant WINDOW_VALID_SHIFT = 144;
    uint256 private constant WINDOW_BLOCK_SHIFT = 160;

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

    struct PriceSnapshot {
        uint160 sqrtPriceX96;
        uint256 timestamp;
    }

    struct VolumeData {
        uint256 currentHourVolume;
        uint256 hourlyVolumes24h;
        uint256 lastHourTimestamp;
        uint8 hoursRecorded;
    }

    mapping(uint256 => NetworkConfig) public networkConfigs;
    mapping(PoolId => PoolDynamicConfig) public dynamicConfigs;
    mapping(PoolId => mapping(address => uint256)) public lastSwapTimestamp;
    /// @notice Emergency mode, kept apart from the per-feature pauses so ending it
    ///         restores the pool exactly as it was. See activateEmergencyMode.
    mapping(PoolId => bool) public emergencyMode;
    mapping(PoolId => PriceSnapshot[]) public priceHistory;
    mapping(PoolId => VolumeData) public poolVolumes;
    /// @dev Packed window. Slot 0: entries of age 0-2 (72 bits each). Slot 1: entries of
    ///      age 3-4, validity mask at bit 144, block of age 0 at bit 160.
    mapping(PoolId => uint256[2]) internal reversalWindow;
    mapping(PoolId => PendingReversalThreshold) public pendingReversalThreshold;

    // Exact-output hook fees stay as PoolManager ERC6909 claims until redemption.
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

    constructor(IPoolManager _poolManager, address admin) BaseHook(_poolManager) {
        require(admin != address(0), "Invalid admin address");
        require(address(_poolManager) != address(0), "Invalid pool manager");

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(FEE_MANAGER_ROLE, admin);
        _grantRole(HOOK_FEE_MANAGER_ROLE, admin);
        _grantRole(PAUSE_MANAGER_ROLE, admin);

        _configureNetwork();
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
        } else if (chainId == 42161) {
            // Arbitrum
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
        } else {
            // Default for unknown networks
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

    /// @dev Gas level: 0 normal, 1 high, 2 very high, 3 extreme. A chain with no gas settings
    ///      (e.g. after a fork changes the chain id) counts as normal gas, never as fee 0.
    function _gasLevel(NetworkConfig memory n) internal view returns (uint8) {
        if (n.highGasMultiplier == 0) return 0;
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
        uint256 volatility;

        if (snapshots.length >= 4) {
            uint256 vol15min = _calculateVolatility(currentPrice, snapshots[snapshots.length - 1].sqrtPriceX96);
            uint256 vol1h = _calculateVolatility(currentPrice, snapshots[0].sqrtPriceX96);
            volatility = (vol15min + vol1h) / 2;
        } else if (snapshots.length > 0) {
            volatility = _calculateVolatility(currentPrice, snapshots[snapshots.length - 1].sqrtPriceX96);
        } else {
            return config.volNormalMultiplier;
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

    function _calculateVolumeMultiplier(PoolId poolId, PoolDynamicConfig memory config) internal view returns (uint16) {
        VolumeData memory volumeData = poolVolumes[poolId];

        if (volumeData.hoursRecorded < MIN_VOLUME_HOURS) {
            return config.volumeNormalMultiplier;
        }

        uint256 avg24h = volumeData.hourlyVolumes24h / uint256(volumeData.hoursRecorded);

        if (avg24h == 0) {
            return config.volumeNormalMultiplier;
        }

        uint256 volumeRatio = (volumeData.currentHourVolume * 10000) / avg24h;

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

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        address user = tx.origin;
        PoolId poolId = key.toId();

        uint24 baseFee = BVCCFeeGovernance.baseFeeOf(poolId);
        (uint24 finalFee, uint8 level, bool dynamicActive) = _ruleFee(poolId, baseFee);
        // Snapshots in every pool, no raw-volume threshold.
        if (dynamicActive) _updatePriceSnapshotIfNeeded(poolId);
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

    /// @dev Ages the window to the current block, records `currentTick` as this block's anchor
    ///      if it is the first swap in it, and widens this block's low/high with it. The tick
    ///      after a swap is the tick before the next one, so every reached tick is seen.
    function _rollWindow(uint256 s0, uint256 s1, int24 currentTick) internal view returns (uint256, uint256) {
        uint256 valid = (s1 >> WINDOW_VALID_SHIFT) & 0x1f;
        uint256 lastBlock = s1 >> WINDOW_BLOCK_SHIFT;
        uint256 t = uint256(uint24(currentTick));

        if (valid != 0 && lastBlock == block.number) {
            if (currentTick < int24(uint24(s0 >> 24))) {
                s0 = (s0 & ~(MASK_TICK << 24)) | (t << 24);
            } else if (currentTick > int24(uint24(s0 >> 48))) {
                s0 = (s0 & ~(MASK_TICK << 48)) | (t << 48);
            }
            return (s0, s1);
        }

        uint256 e0 = s0 & MASK_SLOT0;
        uint256 e1 = s1 & MASK_SLOT1;
        if (valid == 0 || block.number < lastBlock || block.number - lastBlock >= REVERSAL_WINDOW_BLOCKS) {
            e0 = 0;
            e1 = 0;
            valid = 0;
        } else {
            // Shift every entry `age` blocks older across the two words.
            uint256 age = block.number - lastBlock;
            uint256 bits = ENTRY_BITS * age;
            uint256 carry = bits <= 216 ? e0 >> (216 - bits) : e0 << (bits - 216);
            e1 = ((e1 << bits) | carry) & MASK_SLOT1;
            e0 = (e0 << bits) & MASK_SLOT0;
            valid = (valid << age) & 0x1f;
        }

        e0 |= t | (t << 24) | (t << 48);
        valid |= 1;
        return (e0, e1 | (valid << WINDOW_VALID_SHIFT) | (block.number << WINDOW_BLOCK_SHIFT));
    }

    /// @dev For every live anchor this swap moves back toward, the farthest the price went
    ///      from it on that side since its block. Returns the surcharge for the largest one.
    function _reversalPenalty(uint256 s0, uint256 s1, int24 currentTick, bool zeroForOne, uint256 tier1Ticks)
        internal
        pure
        returns (uint24, uint256)
    {
        uint256 valid = (s1 >> WINDOW_VALID_SHIFT) & 0x1f;
        uint256 maxDisplacement;
        int24 runLow = type(int24).max;
        int24 runHigh = type(int24).min;
        for (uint256 age; age < REVERSAL_WINDOW_BLOCKS; ++age) {
            if (valid & (uint256(1) << age) == 0) continue;
            uint256 e = age < 3 ? s0 >> (ENTRY_BITS * age) : s1 >> (ENTRY_BITS * (age - 3));
            int24 anchor = int24(uint24(e));
            int24 low = int24(uint24(e >> 24));
            int24 high = int24(uint24(e >> 48));
            // Extremes over this anchor's block and every later block.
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

        Currency feeCurrency;

        if (isExactIn) {
            feeCurrency = outputIsToken0 ? key.currency0 : key.currency1;
        } else {
            feeCurrency = inputIsToken0 ? key.currency0 : key.currency1;
        }

        if (isExactIn) {
            poolManager.take(feeCurrency, address(this), feeAmount);
        } else {
            // Mint an internal claim before router settlement; PoolManager later nets this
            // negative hook delta against the positive afterSwap return delta.
            poolManager.mint(address(this), feeCurrency.toId(), feeAmount);
            address token = Currency.unwrap(feeCurrency);
            accruedInputClaimFees[token] += feeAmount;
            emit InputClaimFeeAccrued(poolId, token, feeAmount);
        }

        return (BaseHook.afterSwap.selector, int128(int256(feeAmount)));
    }

    function _getCurrentPrice(PoolId poolId) internal view returns (uint160) {
        (uint160 sqrtPriceX96, , , ) = poolManager.getSlot0(poolId);
        return sqrtPriceX96;
    }

    function _calculateVolatility(uint160 currentPrice, uint160 historicPrice) internal pure returns (uint256) {
        if (historicPrice == 0) return 0;

        uint256 priceDiff = currentPrice > historicPrice ? currentPrice - historicPrice : historicPrice - currentPrice;

        return (priceDiff * 10000) / historicPrice;
    }

    function _updatePriceSnapshotIfNeeded(PoolId poolId) internal {
        PriceSnapshot[] storage snapshots = priceHistory[poolId];

        if (snapshots.length > 0) {
            if (block.timestamp - snapshots[snapshots.length - 1].timestamp < SNAPSHOT_INTERVAL) {
                return;
            }
        }

        uint160 currentPrice = _getCurrentPrice(poolId);

        if (snapshots.length >= 4) {
            for (uint i = 0; i < 3; i++) {
                snapshots[i] = snapshots[i + 1];
            }
            snapshots[3] = PriceSnapshot({sqrtPriceX96: currentPrice, timestamp: block.timestamp});
        } else {
            snapshots.push(PriceSnapshot({sqrtPriceX96: currentPrice, timestamp: block.timestamp}));
        }
    }

    function _updateVolumeTracking(PoolId poolId, uint256 swapAmount) internal {
        VolumeData storage volumeData = poolVolumes[poolId];

        // First swap of the pool opens the first hour; do not record an empty hour before it.
        if (volumeData.lastHourTimestamp == 0) {
            volumeData.lastHourTimestamp = block.timestamp;
        } else if (block.timestamp - volumeData.lastHourTimestamp >= HOUR_SECONDS) {
            volumeData.hourlyVolumes24h += volumeData.currentHourVolume;
            volumeData.currentHourVolume = 0;
            volumeData.lastHourTimestamp = block.timestamp;

            if (volumeData.hoursRecorded < 24) {
                volumeData.hoursRecorded++;
            } else {
                volumeData.hourlyVolumes24h = (volumeData.hourlyVolumes24h * 23) / 24;
            }
        }

        volumeData.currentHourVolume += swapAmount;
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

    function setNetworkGasThresholds(uint256 normalThreshold, uint256 highThreshold, uint256 veryHighThreshold) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(normalThreshold < highThreshold, "Invalid thresholds");
        require(highThreshold < veryHighThreshold, "Invalid thresholds");

        uint256 chainId = block.chainid;
        NetworkConfig storage config = networkConfigs[chainId];

        config.normalGasThreshold = normalThreshold;
        config.highGasThreshold = highThreshold;
        config.veryHighGasThreshold = veryHighThreshold;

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

    /// @notice Redeem exact-output input-currency fees held as PoolManager ERC6909 claims.
    /// @dev Use a separate unlock because the input asset can be absent during afterSwap.
    function withdrawInputClaimFees(address token, address to, uint256 amount)
        external
        onlyRole(HOOK_FEE_MANAGER_ROLE)
        nonReentrant
    {
        require(to != address(0), "Invalid recipient address");
        require(amount > 0, "Amount must be > 0");
        require(accruedInputClaimFees[token] >= amount, "Insufficient accrued claims");

        Currency currency = Currency.wrap(token);
        require(poolManager.balanceOf(address(this), currency.toId()) >= amount, "Insufficient claim balance");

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
        require(pendingClaimRedemption != bytes32(0) && keccak256(data) == pendingClaimRedemption, "No redemption pending");

        (Currency currency, address to, uint256 amount) = abi.decode(data, (Currency, address, uint256));
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, to, amount);

        return bytes("");
    }

    function withdrawHookFees(address token, address to, uint256 amount) external onlyRole(HOOK_FEE_MANAGER_ROLE) nonReentrant {
        require(token != address(0), "Use withdrawNative for native token");
        require(to != address(0), "Invalid recipient address");
        require(amount > 0, "Amount must be > 0");

        uint256 balance = IERC20(token).balanceOf(address(this));
        require(balance >= amount, "Insufficient balance");

        IERC20(token).safeTransfer(to, amount);
        emit HookFeesWithdrawn(token, to, amount);
    }

    function withdrawNative(address to, uint256 amount) external onlyRole(HOOK_FEE_MANAGER_ROLE) nonReentrant {
        require(to != address(0), "Invalid recipient address");
        require(amount > 0, "Amount must be > 0");
        require(address(this).balance >= amount, "Insufficient native balance");

        (bool success, ) = to.call{value: amount}("");
        require(success, "Native transfer failed");

        emit NativeFeesWithdrawn(to, amount);
    }

    // ============ VIEW FUNCTIONS ============

    function getPoolBaseFee(PoolKey calldata key) external view returns (uint24) {
        return BVCCFeeGovernance.baseFeeOf(key.toId());
    }

    /// @notice F a swap would get now, before the reversal surcharge (it depends on direction).
    /// @dev F is not what the swapper pays: LPs take 0.9F and the hook adds hookFeePpm(F).
    ///      Use quoteSwapFee for the full cost. `status` is kept for ABI compatibility and is empty.
    function previewFee(PoolKey calldata key, address user) external view returns (uint24 baseFee, uint24 finalFee, uint256 currentGas, string memory gasLevel, bool penaltyWouldApply, bool dynamicActive, string memory status) {
        PoolId poolId = key.toId();
        baseFee = BVCCFeeGovernance.baseFeeOf(poolId);
        uint8 level;
        (finalFee, level, dynamicActive) = _ruleFee(poolId, baseFee);
        gasLevel = _levelName(level);
        currentGas = tx.gasprice;

        penaltyWouldApply = !_effectiveConfig(poolId).pausedAntiBot && (block.timestamp - lastSwapTimestamp[poolId][user] < COOLDOWN_SECONDS);
        if (penaltyWouldApply) {
            uint256 withPenalty = uint256(finalFee) + REPEAT_PENALTY_FEE;
            finalFee = withPenalty > MAX_FINAL_FEE ? MAX_FINAL_FEE : uint24(withPenalty);
        }
        status;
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

        VolumeData memory volumeData = poolVolumes[poolId];
        volume24h = volumeData.hourlyVolumes24h + volumeData.currentHourVolume;

        // v5: no lite mode; true once the volume multiplier has enough history to act.
        usingPreciseData = volumeData.hoursRecorded >= MIN_VOLUME_HOURS;
        snapshotCount = priceHistory[poolId].length;

        currentGas = tx.gasprice;

        gasLevel = _levelName(_gasLevel(netConfig));

        return (baseFee, config.enabled, volume24h, usingPreciseData, snapshotCount, currentGas, gasLevel);
    }

    function getCurrentNetworkConfig() external view returns (NetworkConfig memory) {
        return networkConfigs[block.chainid];
    }

    /// @return maxBaseFee Max base fee (F before dynamic/gas changes and surcharges).
    /// @return maxFinalFee Max F (MAX_FINAL_FEE).
    /// @return maxSwapperFee Max total the swapper pays, LP fee + hook fee (MAX_SWAPPER_FEE).
    /// @return penaltyFee Cooldown surcharge added to F.
    /// @return cooldownSeconds Cooldown window per tx.origin.
    function getSecurityLimits() external pure returns (uint24 maxBaseFee, uint24 maxFinalFee, uint24 maxSwapperFee, uint24 penaltyFee, uint256 cooldownSeconds) {
        return (MAX_BASE_FEE, MAX_FINAL_FEE, MAX_SWAPPER_FEE, REPEAT_PENALTY_FEE, COOLDOWN_SECONDS);
    }

    function getNativeBalance() external view returns (uint256) {
        return address(this).balance;
    }
}
