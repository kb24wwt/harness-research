// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IFireRegistry } from "./interfaces/IFireRegistry.sol";
import { FireToken } from "./FireToken.sol";
import { IFuelVault } from "./interfaces/IFuelVault.sol";
import { IFireGraduator } from "./interfaces/IFireGraduator.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { IUniswapV3Factory, IUniswapV3Pool } from "./interfaces/IUniswapV3.sol";

/// @title FireLaunch
/// @author Fire Protocol
/// @notice Token creation and V3 pool initialization for Fire token launches
/// @dev This is the main contract for launching tokens. It handles:
///      - Token creation with skim hook and vesting
///      - V3 pool creation and initialization at starting price
///      - Transferring tokens to FireGraduator for position creation
///      - Storing launch state and beneficiaries
///
/// ## Token Launch Flow
/// ```
/// 1. Creator calls ignite() with parameters
/// 2. FireToken deployed with skim hook (tokens minted to FireLaunch)
/// 3. V3 pool created and initialized at starting price
/// 4. Position tokens transferred to FireGraduator
/// 5. FireGraduator.createPositions() called to create bonding curve
/// 6. Creator allocation split between vesting and FuelVault credits
/// 7. Beneficiaries stored for post-graduation streaming
/// ```
///
/// ## Position Ownership
/// Positions are owned by FireGraduator, not FireLaunch. This allows
/// FireGraduator to directly burn/collect from positions during graduation.
///
/// ## Graduation (handled by FireGraduator)
/// When price reaches graduation tick, FireGraduator burns all positions,
/// distributes fees, mints a full-range NFT, and sends it to FireStream.
///
contract FireLaunch is ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // ============ Structs ============

    /// @notice State for a launched token
    /// @dev Storage-optimized layout (7 slots instead of 9):
    ///      Slot 1: token (20) + feeTier (3) + tickSpacing (3) + graduationFeeBps (2) + isToken0 (1) + graduated (1) = 30
    ///      Slot 2: numeraire (20) + graduationTick (3) = 23
    ///      Slot 3: pool (20)
    ///      Slot 4: creator (20)
    ///      Slot 5: graduatedNftId (32)
    ///      Slot 6: graduationConditionMetAt (32)
    ///      Slot 7: createdAt (32)
    struct LaunchState {
        // Slot 1: packed with token address
        address token;              // FireToken address (20 bytes)
        uint24 feeTier;             // Pool fee tier (3 bytes)
        int24 tickSpacing;          // Pool tick spacing (3 bytes)
        uint16 graduationFeeBps;    // Snapshot of registry value at creation (2 bytes)
        bool isToken0;              // Whether asset is token0 in pool (1 byte)
        bool graduated;             // Whether token has graduated (1 byte)
        // Slot 2: packed with numeraire address
        address numeraire;          // Quote token (20 bytes)
        int24 graduationTick;       // Target tick for graduation (3 bytes)
        // Slot 3
        address pool;               // V3 pool address
        // Slot 4
        address creator;            // Token creator
        // Slot 5
        uint256 graduatedNftId;     // NFT ID after graduation
        // Slot 6
        uint256 graduationConditionMetAt; // Timestamp for grace period
        // Slot 7
        uint256 createdAt;          // Launch timestamp for force graduation
    }

    /// @notice Parameters for ignite()
    struct IgniteParams {
        string name;                // Token name
        string symbol;              // Token symbol
        uint256 totalSupply;        // Total token supply
        address numeraire;          // Quote token (e.g., WETH)
        int24 tickLower;            // Bonding curve start tick
        int24 tickUpper;            // Graduation tick
        uint24 feeTier;             // Pool fee tier
        uint16 skimBps;             // Skim percentage for fuel
        uint16 creatorAllocationBps; // Creator's % of total supply
        uint16 maxShareToBeSoldBps; // % going to bonding curve
        uint16 numPositions;        // Number of positions (0 = default)
        uint256 vestingDuration;    // Vesting duration (0 = default)
        bytes32 salt;               // CREATE2 salt for deterministic token address
    }

    // ============ Immutable State ============

    /// @notice FireRegistry for protocol configuration
    IFireRegistry public immutable registry;

    /// @notice Uniswap V3 Factory
    IUniswapV3Factory public immutable factory;

    /// @notice FuelVault for fuel credit management
    IFuelVault public immutable fuelVault;

    /// @notice Uniswap V3 NonfungiblePositionManager
    /// @dev Passed to FireToken to block LP additions during auction
    address public immutable nftPositionManager;

    // ============ State ============

    /// @notice Mapping of token address to launch state
    mapping(address => LaunchState) public launches;

    /// @notice Reverse lookup: NFT ID to token address
    mapping(uint256 => address) public nftIdToToken;

    /// @notice Whether public graduation recording is enabled
    bool public graduationRecordingEnabled = true;

    // ============ Events ============

    event TokenIgnited(
        address indexed token,
        address indexed creator,
        address indexed pool,
        uint256 totalSupply,
        uint16 skimBps,
        int24 tickLower,
        int24 tickUpper
    );

    event GraduationConditionRecorded(
        address indexed token,
        uint256 timestamp
    );

    event Graduated(
        address indexed token,
        uint256 indexed nftId
    );

    event GraduatorSet(address indexed graduator);

    event GraduationRecordingEnabledUpdated(bool enabled);

    // ============ Errors ============

    error ZeroSupply();
    error SupplyExceedsUint128();
    error NumeraireNotApproved();
    error FeeTierNotApproved();
    error InvalidFeeTier();
    error InvalidTickRange();
    error TickNotAligned();
    error CreatorAllocTooHigh();
    error SkimTooHigh();
    error AllocationsAbove90Percent();
    error ZeroPositions();
    error TooFewPositions();
    error TooManyPositions();
    error VestingDurationTooShort();
    error VestingDurationTooLong();
    error EmptyName();
    error EmptySymbol();
    error MaxShareToBeSoldTooLow();
    error RequiredCreatorVestingUnset();
    error ZeroAddress();
    error PoolAlreadyInitialized();
    error TotalSupplyMismatch();
    error TickRangeMismatch();
    error FeeTierMismatch();
    error SkimBpsMismatch();
    error CreatorAllocationMismatch();
    error MaxShareToBeSoldMismatch();
    error NumPositionsMismatch();
    error VestingDurationMismatch();
    error OnlyOwner();
    error OnlyGraduator();
    error GraduationRecordingDisabled();
    error GraduatorAlreadySet();
    error AlreadyGraduated();
    error ConditionAlreadyRecorded();
    error ConditionNotMet();

    // ============ Constructor ============

    /// @notice Deploy FireLaunch
    /// @param registry_ FireRegistry for configuration
    /// @param factory_ Uniswap V3 Factory
    /// @param fuelVault_ FuelVault for credit management
    /// @param nftPositionManager_ Uniswap V3 NonfungiblePositionManager
    constructor(
        IFireRegistry registry_,
        IUniswapV3Factory factory_,
        IFuelVault fuelVault_,
        address nftPositionManager_
    ) {
        registry = registry_;
        factory = factory_;
        fuelVault = fuelVault_;
        nftPositionManager = nftPositionManager_;
    }

    // ============ Token Launch ============

    /// @notice Internal struct to reduce stack depth
    struct IgniteContext {
        uint256 creatorAllocation;
        uint256 tokensToSell;
        uint256 tailTokens;
        uint16 numPositions;
        uint256 vestingDuration;
        uint256 creatorToVault;
        uint256 creatorToVesting;
        address pool;
        bool isToken0;
        int24 tickSpacing;
    }

    /// @notice Launch a new token with bonding curve
    /// @param params Launch parameters
    /// @return token The created FireToken address
    /// @dev Creates token, pool, and positions. Validates all parameters.
    function ignite(IgniteParams calldata params) external nonReentrant whenNotPaused returns (address token) {
        // === Validation ===
        _validateParams(params);

        // === Build Context ===
        IgniteContext memory ctx = _buildIgniteContext(params);

        // === Deploy FireToken ===
        token = _deployToken(params, ctx);

        // === Determine Token Ordering ===
        ctx.isToken0 = token < params.numeraire;

        // === Setup Pool ===
        ctx.pool = _setupPool(token, params, ctx.isToken0);

        // === Set Pool on Token ===
        FireToken(token).setPool(ctx.pool);

        // === Store Launch State ===
        _storeLaunchState(token, params, ctx);

        // === Emit TokenIgnited ===
        emit TokenIgnited(token, msg.sender, ctx.pool, params.totalSupply, params.skimBps, params.tickLower, params.tickUpper);

        // === Transfer Position Tokens to Graduator and Create Positions ===
        uint256 positionTokens = ctx.tokensToSell + ctx.tailTokens;
        IERC20(token).safeTransfer(graduator, positionTokens);

        IFireGraduator(graduator).createPositions(
            token,
            ctx.pool,
            params.tickLower,
            params.tickUpper,
            ctx.tickSpacing,
            ctx.isToken0,
            ctx.numPositions,
            ctx.tokensToSell,
            ctx.tailTokens
        );

        // === Send Creator Credits to FuelVault ===
        if (ctx.creatorToVault > 0) {
            IERC20(token).safeTransfer(address(fuelVault), ctx.creatorToVault);
            fuelVault.deposit(msg.sender, token, ctx.creatorToVault);
        }

        return token;
    }

    /// @notice Build context for ignite
    /// @dev Uses user-supplied values directly (no defaults - validation ensures values are valid)
    function _buildIgniteContext(IgniteParams calldata params) internal view returns (IgniteContext memory ctx) {
        ctx.creatorAllocation = (params.totalSupply * params.creatorAllocationBps) / 10000;
        ctx.tokensToSell = (params.totalSupply * params.maxShareToBeSoldBps) / 10000;
        ctx.tailTokens = params.totalSupply - ctx.creatorAllocation - ctx.tokensToSell;

        ctx.numPositions = params.numPositions;
        ctx.vestingDuration = params.vestingDuration;

        ctx.creatorToVault = (ctx.creatorAllocation * registry.creatorGiftBalanceCaptureBps()) / 10000;
        ctx.creatorToVesting = ctx.creatorAllocation - ctx.creatorToVault;

        ctx.tickSpacing = factory.feeAmountTickSpacing(params.feeTier);
    }

    /// @notice Deploy FireToken using CREATE2 for deterministic addresses
    /// @dev Non-vesting tokens are minted to FireLaunch for distribution.
    ///      Uses CREATE2 with salt for address mining (ensures token < numeraire).
    function _deployToken(
        IgniteParams calldata params,
        IgniteContext memory ctx
    ) internal returns (address token) {
        token = address(new FireToken{ salt: params.salt }(
            params.name,
            params.symbol,
            params.totalSupply,
            address(fuelVault),
            address(this),
            graduator,
            nftPositionManager,
            params.skimBps,
            ctx.vestingDuration,
            msg.sender,
            ctx.creatorToVesting,
            address(this)
        ));
    }

    /// @notice Setup V3 pool
    /// @dev Creates pool if needed, then initializes at starting price.
    ///      Reverts if pool already exists and is initialized (safety check).
    function _setupPool(
        address token,
        IgniteParams calldata params,
        bool isToken0
    ) internal returns (address pool) {
        pool = factory.getPool(token, params.numeraire, params.feeTier);

        if (pool == address(0)) {
            // Pool doesn't exist, create it
            pool = factory.createPool(token, params.numeraire, params.feeTier);
        } else {
            // Pool exists - check if already initialized
            (uint160 sqrtPriceX96Existing,,,,,, ) = IUniswapV3Pool(pool).slot0();
            if (sqrtPriceX96Existing != 0) revert PoolAlreadyInitialized();
        }

        // Initialize pool at starting price
        int24 startTick = isToken0 ? params.tickLower : params.tickUpper;
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(startTick);
        IUniswapV3Pool(pool).initialize(sqrtPriceX96);

        return pool;
    }

    /// @notice Store launch state
    function _storeLaunchState(
        address token,
        IgniteParams calldata params,
        IgniteContext memory ctx
    ) internal {
        LaunchState storage state = launches[token];
        state.token = token;
        state.numeraire = params.numeraire;
        state.pool = ctx.pool;
        state.creator = msg.sender;
        state.feeTier = params.feeTier;
        state.tickSpacing = ctx.tickSpacing;
        state.graduationTick = ctx.isToken0 ? params.tickUpper : params.tickLower;
        state.isToken0 = ctx.isToken0;
        state.createdAt = block.timestamp;
        state.graduationFeeBps = registry.graduationFeeBps();
    }

    // ============ Validation ============

    /// @notice Validate ignite parameters
    /// @dev Two-phase validation:
    ///      1. Bounds validation - checks values are within allowed ranges
    ///      2. Registry requirements - if registry has non-zero values, params MUST match
    function _validateParams(IgniteParams calldata params) internal view {
        // --- Phase 1: Bounds Validation ---
        _validateBounds(params);

        // --- Phase 2: Registry Requirements ---
        _validateRegistryRequirements(params);
    }

    /// @notice Validate parameters are within allowed bounds
    function _validateBounds(IgniteParams calldata params) internal view {
        // Name and symbol must not be empty
        if (bytes(params.name).length == 0) revert EmptyName();
        if (bytes(params.symbol).length == 0) revert EmptySymbol();

        // Supply must be non-zero and fit in uint128
        if (params.totalSupply == 0) revert ZeroSupply();
        if (params.totalSupply > type(uint128).max) revert SupplyExceedsUint128();

        // Numeraire must be approved
        if (!registry.approvedNumeraires(params.numeraire)) revert NumeraireNotApproved();

        // Fee tier must be approved in registry
        if (!registry.approvedFeeTiers(params.feeTier)) revert FeeTierNotApproved();

        // Fee tier must be valid (has tick spacing in V3 factory)
        int24 tickSpacing = factory.feeAmountTickSpacing(params.feeTier);
        if (tickSpacing == 0) revert InvalidFeeTier();

        // Tick range must be valid and aligned
        if (params.tickLower >= params.tickUpper) revert InvalidTickRange();
        if (params.tickLower % tickSpacing != 0) revert TickNotAligned();
        if (params.tickUpper % tickSpacing != 0) revert TickNotAligned();

        // Skim must be within max
        if (params.skimBps > registry.maxSkimBps()) revert SkimTooHigh();

        // Creator allocation must be within max
        if (params.creatorAllocationBps > registry.maxCreatorAllocationBps()) revert CreatorAllocTooHigh();

        // Combined allocation cannot exceed 90% to allow for graduation tail
        if (params.creatorAllocationBps + params.maxShareToBeSoldBps > 9000) revert AllocationsAbove90Percent();

        // Require a vesting duration when creator allocation is not fully gifted
        if (params.creatorAllocationBps > 0 && registry.creatorGiftBalanceCaptureBps() != 10000 && registry.requiredVestingDuration() == 0) revert RequiredCreatorVestingUnset();

        // Max shares to be sold must meet minimum
        if (params.maxShareToBeSoldBps < registry.minMaxShareToBeSoldBps()) revert MaxShareToBeSoldTooLow();

        // Position count must be within bounds
        if (params.numPositions == 0) revert ZeroPositions();
        if (params.numPositions < registry.minPositions()) revert TooFewPositions();
        if (params.numPositions > registry.maxPositions()) revert TooManyPositions();

        // Vesting duration must be within bounds
        if (params.creatorAllocationBps > 0 && registry.creatorGiftBalanceCaptureBps() < 10000 && params.vestingDuration < registry.minVestingDuration()) revert VestingDurationTooShort();
        if (params.creatorAllocationBps > 0 && registry.creatorGiftBalanceCaptureBps() < 10000 && params.vestingDuration > registry.maxVestingDuration()) revert VestingDurationTooLong();
    }

    /// @notice Validate parameters match registry requirements (if set)
    /// @dev If registry has a non-zero required value, user param MUST match exactly
    function _validateRegistryRequirements(IgniteParams calldata params) internal view {
        uint256 req;
        uint24 reqU24;
        uint16 reqU16;

        // Total supply
        req = registry.requiredTotalSupply();
        if (req != 0 && params.totalSupply != req) revert TotalSupplyMismatch();

        // Tick validation: supports both normal and reverse tick ordering
        // Normal: tickLower = requiredTickLower, tickUpper = requiredTickUpper
        // Reverse: tickLower = -requiredTickUpper, tickUpper = -requiredTickLower
        int24 reqTickLower = registry.requiredTickLower();
        int24 reqTickUpper = registry.requiredTickUpper();
        if (reqTickLower != 0 || reqTickUpper != 0) {
            bool normalMatch = (params.tickLower == reqTickLower && params.tickUpper == reqTickUpper);
            bool reverseMatch = (params.tickLower == -reqTickUpper && params.tickUpper == -reqTickLower);
            if (!normalMatch && !reverseMatch) revert TickRangeMismatch();
        }

        // Fee tier
        reqU24 = registry.requiredFeeTier();
        if (reqU24 != 0 && params.feeTier != reqU24) revert FeeTierMismatch();

        // Skim bps
        reqU16 = registry.requiredSkimBps();
        if (reqU16 != 0 && params.skimBps != reqU16) revert SkimBpsMismatch();

        // Creator allocation & max share to be sold (set atomically, so enforce both if either is set)
        uint16 reqCreator = registry.requiredCreatorAllocationBps();
        uint16 reqSold = registry.requiredMaxShareToBeSoldBps();
        if (reqCreator != 0 || reqSold != 0) {
            if (params.creatorAllocationBps != reqCreator) revert CreatorAllocationMismatch();
            if (params.maxShareToBeSoldBps != reqSold) revert MaxShareToBeSoldMismatch();
        }

        // Num positions
        reqU16 = registry.requiredNumPositions();
        if (reqU16 != 0 && params.numPositions != reqU16) revert NumPositionsMismatch();

        // Vesting duration
        req = registry.requiredVestingDuration();
        if (req != 0 && params.vestingDuration != req) revert VestingDurationMismatch();
    }

    // ============ Graduator Functions ============

    /// @notice Address of the FireGraduator contract
    address public graduator;

    /// @notice Set the graduator address (only callable once)
    /// @param graduator_ The FireGraduator contract address
    function setGraduator(address graduator_) external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        if (graduator != address(0)) revert GraduatorAlreadySet();
        if (graduator_ == address(0)) revert ZeroAddress();
        graduator = graduator_;
        emit GraduatorSet(graduator_);
    }

    /// @notice Mark a token as graduated (only callable by graduator)
    /// @param token Token address
    /// @param nftId NFT ID of the graduated position
    function setGraduated(address token, uint256 nftId) external {
        if (msg.sender != graduator) revert OnlyGraduator();
        LaunchState storage state = launches[token];
        state.graduated = true;
        state.graduatedNftId = nftId;
        nftIdToToken[nftId] = token;
        emit Graduated(token, nftId);
    }

    /// @notice Record when graduation condition is first met
    /// @param token Token address
    /// @dev Can be disabled by owner via setGraduationRecordingEnabled
    function recordGraduationCondition(address token) external {
        if (!graduationRecordingEnabled) revert GraduationRecordingDisabled();
        LaunchState storage state = launches[token];
        if (state.graduated) revert AlreadyGraduated();
        if (state.graduationConditionMetAt != 0) revert ConditionAlreadyRecorded();

        (, int24 currentTick,,,,,) = IUniswapV3Pool(state.pool).slot0();
        bool canGrad = state.isToken0
            ? currentTick >= state.graduationTick
            : currentTick <= state.graduationTick;
        if (!canGrad) revert ConditionNotMet();

        state.graduationConditionMetAt = block.timestamp;
        emit GraduationConditionRecorded(token, block.timestamp);
    }

    /// @notice Enable or disable public graduation recording
    /// @param enabled True to enable, false to disable
    function setGraduationRecordingEnabled(bool enabled) external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        graduationRecordingEnabled = enabled;
        emit GraduationRecordingEnabledUpdated(enabled);
    }

    // ============ View Functions ============

    /// @notice Get launch state for a token
    function getLaunchState(address token) external view returns (LaunchState memory) {
        return launches[token];
    }

    // ============ Pause Functions ============

    /// @notice Pause the contract (owner only)
    /// @dev Pauses ignite() to prevent new token launches.
    function pause() external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        _pause();
    }

    /// @notice Unpause the contract (owner only)
    function unpause() external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        _unpause();
    }
}
