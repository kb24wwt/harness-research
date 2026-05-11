// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { IFireRegistry } from "./interfaces/IFireRegistry.sol";
import { IUniswapV3Factory } from "./interfaces/IUniswapV3.sol";

/// @title FireRegistry
/// @author Fire Protocol
/// @notice Protocol-level configuration for Fire token launches
/// @dev This contract holds all configurable parameters for the Fire protocol.
///      It acts as a central registry that other contracts (FireLaunch, FuelVault, etc.)
///      read from to get current protocol settings. Only the owner can modify settings.
///
/// ## Architecture Overview
/// ```
/// ┌─────────────────────────────────────────────────────────────────────┐
/// │                        FireRegistry (this contract)                  │
/// │  ─────────────────────────────────────────────────────────────────  │
/// │  Stores: guardian, treasury, integrator (Kumbaya), fee settings,    │
/// │          vesting config, position config, approved numeraires       │
/// └─────────────────────────────────────────────────────────────────────┘
///                                  │
///          ┌───────────────────────┼────────────────────────┐
///          ▼                       ▼                        ▼
///    FireLaunch             FuelVault                 FireStream
///    (reads config)         (reads config)            (reads config)
/// ```
///
/// ## Key Concepts
/// - **guardian**: Authorized to trigger graduations and relay fuel gifts
/// - **treasury**: Fire protocol's treasury (receives graduation fees)
/// - **integrator**: Kumbaya platform address (receives streaming fees post-graduation)
/// - **Basis Points (bps)**: All percentages use basis points (100 bps = 1%, 10000 bps = 100%)
///
contract FireRegistry is IFireRegistry, Ownable {
    // ============ Constants ============
    // These values are hardcoded and cannot be changed after deployment

    /// @notice Minimum number of bonding curve positions allowed per launch
    /// @dev More positions = smoother curve but higher gas. 5 is a reasonable floor.
    uint16 public constant MIN_POSITIONS = 5;

    /// @notice Maximum number of bonding curve positions allowed per launch
    /// @dev Too many positions waste gas. 50 provides good curve granularity.
    uint16 public constant MAX_POSITIONS = 50;

    /// @notice Minimum vesting duration for creator tokens (90 days)
    /// @dev Prevents creators from immediately dumping tokens
    uint256 public constant MIN_VESTING_DURATION = 90 days;

    /// @notice Maximum vesting duration for creator tokens (2 years)
    /// @dev Reasonable upper bound for vesting schedules
    uint256 public constant MAX_VESTING_DURATION = 730 days;

    /// @notice Maximum skim percentage from token purchases (15%)
    /// @dev Skim redirects a % of each buy to FuelVault as fuel credits
    uint16 public constant MAX_SKIM_BPS = 1500;

    /// @notice Maximum creator allocation (20% of total supply)
    /// @dev Prevents creators from pre-allocating too many tokens
    uint16 public constant MAX_CREATOR_ALLOCATION_BPS = 2000;

    /// @notice Minimum burn countdown after graduation (1 days)
    /// @dev Gives creators time to claim their gifted fuel credits
    uint256 public constant MIN_BURN_COUNTDOWN = 1 days;

    /// @notice Maximum burn countdown after graduation (90 days)
    /// @dev Upper bound for the grace period before unclaimed credits burn
    uint256 public constant MAX_BURN_COUNTDOWN = 90 days;

    /// @notice Minimum grace period before permissionless graduation (1 hour)
    /// @dev Short delay after graduation condition is met before anyone can trigger it
    uint256 public constant MIN_GRACE_PERIOD = 1 hours;

    /// @notice Maximum grace period before permissionless graduation (7 days)
    /// @dev Upper bound for guardian's exclusive graduation window
    uint256 public constant MAX_GRACE_PERIOD = 7 days;

    /// @notice Minimum force graduation delay (90 days = 3 months)
    /// @dev Protocol cannot set force graduation delay below this
    uint256 public constant MIN_FORCE_GRADUATION_DELAY = 90 days;

    // ============ Immutable State ============

    /// @notice Uniswap V3 factory for tick spacing lookups
    /// @dev Used to validate tick alignment against fee tier
    address public immutable factory;

    // ============ State Variables ============
    // These can be modified by the owner through setter functions

    /// @notice Address authorized to relay fuel gifts and trigger graduations
    /// @dev The guardian can graduate tokens immediately (no grace period wait)
    address public guardian;

    /// @notice Fire protocol treasury address
    /// @dev Receives graduationFeeBps % of fees at graduation and pre-graduation claims
    address public treasury;

    /// @notice Integrator (Kumbaya) address for fee sharing
    /// @dev Receives remainder of graduation fees (100% - graduationFeeBps)
    address public integrator;

    /// @notice Fire's fee on pre-graduation claims and at graduation (basis points)
    /// @dev Example: 500 = 5% goes to treasury, 95% to integrator
    uint16 public graduationFeeBps;

    /// @notice Percentage of gifted fuel that vests vs. becomes liquid (basis points)
    /// @dev Example: 5000 = 50% vests (unlocks at graduation), 50% liquid immediately
    uint16 public fuelVestedBps;

    /// @notice Percentage of creator allocation sent to FuelVault as credits (basis points)
    /// @dev Remainder goes directly to creator's linear vesting schedule
    uint16 public creatorGiftBalanceCaptureBps;

    /// @notice Time after graduation before unclaimed fuel credits are burned (seconds)
    /// @dev Creators have this long to withdraw their gifted credits post-graduation
    uint256 public burnCountdownDuration;

    /// @notice Time after graduation condition met before permissionless graduation (seconds)
    /// @dev Guardian can graduate immediately; others must wait this long
    uint256 public gracePeriodDuration;

    /// @notice Minimum gift amount to prevent dust attacks
    /// @dev Set low (1e12) to support meme coins with small values
    uint256 public minGiftAmount;

    /// @notice Minimum maxShareToBeSoldBps allowed for launches (basis points)
    /// @dev Ensures sufficient liquidity in bonding curve. Default 3000 = 30%
    uint16 public minMaxShareToBeSoldBps;

    /// @notice Delay before force graduation is allowed (seconds)
    /// @dev After this time, anyone can graduate the token regardless of price
    /// @dev Default 180 days (6 months), minimum 90 days (3 months)
    uint256 public forceGraduationDelay;

    /// @notice Mapping of approved numeraire tokens (e.g., WETH)
    /// @dev Only tokens in this mapping can be used as the numeraire for launches
    mapping(address => bool) public approvedNumeraires;

    /// @notice Mapping of approved fee tiers (100, 500, 3000, 10000)
    /// @dev Only fee tiers in this mapping can be used for token launches
    mapping(uint24 => bool) public approvedFeeTiers;

    // ============ Streaming Recipients ============

    /// @notice Protocol-defined streaming fee recipients
    /// @dev Creator is added at runtime as the final recipient with remaining bps
    StreamingRecipient[] internal _streamingRecipients;

    /// @notice Total bps allocated to protocol streaming recipients
    /// @dev Creator gets 10000 - this value
    uint16 public streamingRecipientsTotalBps;

    /// @notice Whether streaming recipients are permanently locked
    /// @dev Once locked, recipients cannot be changed
    bool public streamingRecipientsLocked;

    // ============ Required Launch Parameters ============
    // If non-zero, these values are REQUIRED for all launches

    /// @notice Required total supply for all launches (0 = any supply allowed)
    /// @dev If set, all token launches must use exactly this supply
    uint256 public requiredTotalSupply;

    /// @notice Required tick lower for bonding curve (0 = any tick allowed)
    /// @dev If set, all launches must use exactly this tick lower
    int24 public requiredTickLower;

    /// @notice Required tick upper for bonding curve (0 = any tick allowed)
    /// @dev If set, all launches must use exactly this tick upper
    int24 public requiredTickUpper;

    /// @notice Required fee tier for pool (0 = any fee tier allowed)
    /// @dev If set, all launches must use exactly this fee tier
    uint24 public requiredFeeTier;

    /// @notice Required skim percentage (0 = any allowed within bounds)
    /// @dev If set, all launches must use exactly this skim percentage
    uint16 public requiredSkimBps;

    /// @notice Required creator allocation percentage (0 = any allowed within bounds)
    /// @dev If set, all launches must use exactly this creator allocation
    uint16 public requiredCreatorAllocationBps;

    /// @notice Required max share to be sold percentage (0 = any allowed)
    /// @dev If set, all launches must use exactly this value
    uint16 public requiredMaxShareToBeSoldBps;

    /// @notice Required number of positions (0 = any allowed within bounds)
    /// @dev If set, all launches must use exactly this number of positions
    uint16 public requiredNumPositions;

    /// @notice Required vesting duration (0 = any allowed within bounds)
    /// @dev If set, all launches must use exactly this vesting duration
    uint256 public requiredVestingDuration;

    // ============ Constructor ============

    /// @notice Constructor parameters for FireRegistry deployment
    /// @dev Using a struct to avoid stack-too-deep errors
    struct ConstructorParams {
        address owner;                      // Contract owner (can modify settings)
        address factory;                    // Uniswap V3 factory for tick spacing
        address guardian;                   // Graduation trigger authority
        address treasury;                   // Fire protocol treasury
        address integrator;                 // Kumbaya platform address
        uint16 graduationFeeBps;            // Fire's fee at graduation (bps)
        uint16 fuelVestedBps;               // % of gifts that vest (bps)
        uint16 creatorGiftBalanceCaptureBps; // % of creator alloc to FuelVault (bps)
        uint256 burnCountdownDuration;      // Grace period for claims post-grad (seconds)
        uint256 gracePeriodDuration;        // Delay before permissionless grad (seconds)
        uint256 forceGraduationDelay;       // Time before force graduation allowed (seconds)
        uint256 minGiftAmount;              // Minimum gift amount (anti-dust)
        uint16 minMaxShareToBeSoldBps;      // Minimum maxShareToBeSoldBps (default 3000 = 30%)
        address[] initialNumeraires;        // Initially approved numeraire tokens
        uint24[] initialFeeTiers;           // Initially approved fee tiers bps
    }

    /// @notice Deploy the FireRegistry with initial configuration
    /// @param params All initialization parameters in a struct
    /// @dev Validates all parameters and emits events for each setting
    constructor(ConstructorParams memory params) Ownable(params.owner) {
        // === Address Validations ===
        if (params.factory == address(0)) revert ZeroAddress();
        if (params.guardian == address(0)) revert ZeroAddress();
        if (params.treasury == address(0)) revert ZeroAddress();
        if (params.integrator == address(0)) revert ZeroAddress();

        // === Set Immutables ===
        factory = params.factory;

        // === Basis Points Validations (max 100%) ===
        if (params.graduationFeeBps > 10000) revert InvalidBps();
        if (params.fuelVestedBps > 10000) revert InvalidBps();
        if (params.creatorGiftBalanceCaptureBps > 10000) revert InvalidBps();

        // === Duration Validations ===
        if (params.burnCountdownDuration < MIN_BURN_COUNTDOWN || params.burnCountdownDuration > MAX_BURN_COUNTDOWN) {
            revert InvalidDuration();
        }
        if (params.gracePeriodDuration < MIN_GRACE_PERIOD || params.gracePeriodDuration > MAX_GRACE_PERIOD) {
            revert InvalidDuration();
        }
        if (params.forceGraduationDelay < MIN_FORCE_GRADUATION_DELAY) {
            revert InvalidDuration();
        }

        // === Other Validations ===
        if (params.minMaxShareToBeSoldBps > 9000) revert InvalidBps();

        // === Set State Variables ===
        guardian = params.guardian;
        treasury = params.treasury;
        integrator = params.integrator;
        graduationFeeBps = params.graduationFeeBps;
        fuelVestedBps = params.fuelVestedBps;
        creatorGiftBalanceCaptureBps = params.creatorGiftBalanceCaptureBps;
        burnCountdownDuration = params.burnCountdownDuration;
        gracePeriodDuration = params.gracePeriodDuration;
        forceGraduationDelay = params.forceGraduationDelay;
        minGiftAmount = params.minGiftAmount;
        minMaxShareToBeSoldBps = params.minMaxShareToBeSoldBps;

        // === Set Initial Approved Numeraires ===
        for (uint256 i = 0; i < params.initialNumeraires.length; i++) {
            if (params.initialNumeraires[i] == address(0)) revert ZeroAddress();
            approvedNumeraires[params.initialNumeraires[i]] = true;
            emit NumeraireApprovalUpdated(params.initialNumeraires[i], true);
        }

        // === Set Initial Approved Fee Tiers ===
        for (uint256 i = 0; i < params.initialFeeTiers.length; i++) {
            approvedFeeTiers[params.initialFeeTiers[i]] = true;
            emit FeeTierApprovalUpdated(params.initialFeeTiers[i], true);
        }

        // === Emit Initialization Events ===
        emit GuardianUpdated(address(0), params.guardian);
        emit TreasuryUpdated(address(0), params.treasury);
        emit IntegratorUpdated(address(0), params.integrator);
        emit GraduationFeeUpdated(0, params.graduationFeeBps);
        emit FuelVestedBpsUpdated(0, params.fuelVestedBps);
        emit CreatorGiftBalanceCaptureBpsUpdated(0, params.creatorGiftBalanceCaptureBps);
        emit BurnCountdownDurationUpdated(0, params.burnCountdownDuration);
        emit GracePeriodDurationUpdated(0, params.gracePeriodDuration);
        emit ForceGraduationDelayUpdated(0, params.forceGraduationDelay);
        emit MinGiftAmountUpdated(0, params.minGiftAmount);
        emit MinMaxShareToBeSoldBpsUpdated(0, params.minMaxShareToBeSoldBps);
    }

    // ============ View Functions ============

    /// @notice Get the contract owner address
    /// @return The current owner address
    /// @dev Overrides Ownable.owner() to satisfy IFireRegistry.owner()
    function owner() public view override(Ownable, IFireRegistry) returns (address) {
        return super.owner();
    }

    /// @notice Get the minimum allowed number of positions
    /// @return MIN_POSITIONS constant (5)
    function minPositions() external pure override returns (uint16) {
        return MIN_POSITIONS;
    }

    /// @notice Get the maximum allowed number of positions
    /// @return MAX_POSITIONS constant (50)
    function maxPositions() external pure override returns (uint16) {
        return MAX_POSITIONS;
    }

    /// @notice Get the minimum allowed vesting duration
    /// @return MIN_VESTING_DURATION constant (90 days)
    function minVestingDuration() external pure override returns (uint256) {
        return MIN_VESTING_DURATION;
    }

    /// @notice Get the maximum allowed vesting duration
    /// @return MAX_VESTING_DURATION constant (730 days)
    function maxVestingDuration() external pure override returns (uint256) {
        return MAX_VESTING_DURATION;
    }

    /// @notice Get the maximum allowed skim percentage
    /// @return MAX_SKIM_BPS constant (1500 = 15%)
    function maxSkimBps() external pure override returns (uint16) {
        return MAX_SKIM_BPS;
    }

    /// @notice Get the maximum allowed creator allocation
    /// @return MAX_CREATOR_ALLOCATION_BPS constant (2000 = 20%)
    function maxCreatorAllocationBps() external pure override returns (uint16) {
        return MAX_CREATOR_ALLOCATION_BPS;
    }

    /// @notice Get the minimum force graduation delay
    /// @return MIN_FORCE_GRADUATION_DELAY constant (90 days = 3 months)
    function minForceGraduationDelay() external pure override returns (uint256) {
        return MIN_FORCE_GRADUATION_DELAY;
    }

    // ============ Admin Functions ============
    // All setters are restricted to the contract owner

    /// @notice Update the guardian address
    /// @param newGuardian New guardian address (cannot be zero)
    /// @dev Guardian can trigger graduations and relay fuel gifts
    function setGuardian(address newGuardian) external override onlyOwner {
        if (newGuardian == address(0)) revert ZeroAddress();
        address old = guardian;
        guardian = newGuardian;
        emit GuardianUpdated(old, newGuardian);
    }

    /// @notice Update the treasury address
    /// @param newTreasury New treasury address (cannot be zero)
    /// @dev Treasury receives Fire's share of graduation fees
    function setTreasury(address newTreasury) external override onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        address old = treasury;
        treasury = newTreasury;
        emit TreasuryUpdated(old, newTreasury);
    }

    /// @notice Update the integrator (Kumbaya) address
    /// @param newIntegrator New integrator address (cannot be zero)
    /// @dev Integrator receives remainder of graduation fees (100% - graduationFeeBps)
    function setIntegrator(address newIntegrator) external override onlyOwner {
        if (newIntegrator == address(0)) revert ZeroAddress();
        address old = integrator;
        integrator = newIntegrator;
        emit IntegratorUpdated(old, newIntegrator);
    }

    /// @notice Update the graduation fee percentage
    /// @param bps New fee in basis points (max 10000 = 100%)
    /// @dev This is Fire's cut of pre-graduation and graduation fees
    function setGraduationFee(uint16 bps) external override onlyOwner {
        if (bps > 10000) revert InvalidBps();
        uint16 old = graduationFeeBps;
        graduationFeeBps = bps;
        emit GraduationFeeUpdated(old, bps);
    }

    /// @notice Update the fuel vested percentage
    /// @param bps New percentage in basis points (max 10000 = 100%)
    /// @dev Controls the liquid vs. vested split when fuel is gifted
    function setFuelVestedBps(uint16 bps) external override onlyOwner {
        if (bps > 10000) revert InvalidBps();
        uint16 old = fuelVestedBps;
        fuelVestedBps = bps;
        emit FuelVestedBpsUpdated(old, bps);
    }

    /// @notice Update the creator gift balance capture percentage
    /// @param bps New percentage in basis points (max 10000 = 100%)
    /// @dev Controls how much of creator's allocation goes to FuelVault vs. direct vesting
    function setCreatorGiftBalanceCaptureBps(uint16 bps) external override onlyOwner {
        if (bps > 10000) revert InvalidBps();
        uint16 old = creatorGiftBalanceCaptureBps;
        creatorGiftBalanceCaptureBps = bps;
        emit CreatorGiftBalanceCaptureBpsUpdated(old, bps);
    }

    /// @notice Update the burn countdown duration
    /// @param duration New duration in seconds (must be within MIN/MAX bounds)
    /// @dev Time after graduation before unclaimed fuel credits are burned
    function setBurnCountdownDuration(uint256 duration) external override onlyOwner {
        if (duration < MIN_BURN_COUNTDOWN || duration > MAX_BURN_COUNTDOWN) {
            revert InvalidDuration();
        }
        uint256 old = burnCountdownDuration;
        burnCountdownDuration = duration;
        emit BurnCountdownDurationUpdated(old, duration);
    }

    /// @notice Update the grace period duration
    /// @param duration New duration in seconds (must be within MIN/MAX bounds)
    /// @dev Time after graduation condition met before anyone can trigger graduation
    function setGracePeriodDuration(uint256 duration) external override onlyOwner {
        if (duration < MIN_GRACE_PERIOD || duration > MAX_GRACE_PERIOD) {
            revert InvalidDuration();
        }
        uint256 old = gracePeriodDuration;
        gracePeriodDuration = duration;
        emit GracePeriodDurationUpdated(old, duration);
    }

    /// @notice Update the force graduation delay
    /// @param duration New delay in seconds (must be >= MIN_FORCE_GRADUATION_DELAY)
    /// @dev Time after launch before anyone can force graduate regardless of price
    function setForceGraduationDelay(uint256 duration) external override onlyOwner {
        if (duration < MIN_FORCE_GRADUATION_DELAY) {
            revert InvalidDuration();
        }
        uint256 old = forceGraduationDelay;
        forceGraduationDelay = duration;
        emit ForceGraduationDelayUpdated(old, duration);
    }

    /// @notice Update the minimum gift amount
    /// @param amount New minimum amount (no upper bound)
    /// @dev Set low to support meme coins; prevents dust attacks
    function setMinGiftAmount(uint256 amount) external override onlyOwner {
        uint256 old = minGiftAmount;
        minGiftAmount = amount;
        emit MinGiftAmountUpdated(old, amount);
    }

    /// @notice Update the minimum maxShareToBeSoldBps
    /// @param bps New minimum in basis points (max 10000)
    /// @dev Controls minimum bonding curve liquidity requirement
    function setMinMaxShareToBeSoldBps(uint16 bps) external override onlyOwner {
        if (bps > 9000) revert InvalidBps();
        uint16 old = minMaxShareToBeSoldBps;
        minMaxShareToBeSoldBps = bps;
        emit MinMaxShareToBeSoldBpsUpdated(old, bps);
    }

    /// @notice Add or remove a numeraire from the approved list
    /// @param numeraire Token address to update (cannot be zero)
    /// @param approved True to approve, false to remove approval
    /// @dev Only approved numeraires can be used for token launches
    function setNumeraireApproval(address numeraire, bool approved) external override onlyOwner {
        if (numeraire == address(0)) revert ZeroAddress();
        approvedNumeraires[numeraire] = approved;
        emit NumeraireApprovalUpdated(numeraire, approved);
    }

    /// @notice Add or remove a fee tier from the approved list
    /// @param feeTier Fee tier to update (100, 500, 3000, 10000)
    /// @param approved True to approve, false to remove approval
    /// @dev Only approved fee tiers can be used for token launches
    function setFeeTierApproval(uint24 feeTier, bool approved) external override onlyOwner {
        approvedFeeTiers[feeTier] = approved;
        emit FeeTierApprovalUpdated(feeTier, approved);
    }

    // ============ Required Launch Parameter Setters ============

    /// @notice Set required total supply (0 = any allowed)
    /// @param supply Required supply for all launches
    function setRequiredTotalSupply(uint256 supply) external override onlyOwner {
        uint256 old = requiredTotalSupply;
        requiredTotalSupply = supply;
        emit RequiredTotalSupplyUpdated(old, supply);
    }

    /// @notice Set required tick range and fee tier atomically
    /// @param tickLower Required tick lower (0 = any allowed)
    /// @param tickUpper Required tick upper (0 = any allowed)
    /// @param feeTier Required fee tier (0 = any allowed)
    /// @dev All three must be set together to ensure tick alignment with fee tier's tick spacing
    function setRequiredTickRangeAndFeeTier(
        int24 tickLower,
        int24 tickUpper,
        uint24 feeTier
    ) external override onlyOwner {
        // (0, 0) means "any tick range allowed" - skip validation
        // Otherwise validate tickLower < tickUpper (0 is a valid tick value)
        bool isUnset = tickLower == 0 && tickUpper == 0;
        if (!isUnset && tickLower >= tickUpper) revert InvalidTickRange();

        // Validate fee tier and tick alignment if fee tier is non-zero
        if (feeTier != 0) {
            int24 tickSpacing = IUniswapV3Factory(factory).feeAmountTickSpacing(feeTier);
            if (tickSpacing == 0) revert InvalidFeeTier();
            // Skip alignment check when ticks are unset
            if (!isUnset) {
                if (tickLower % tickSpacing != 0) revert TickNotAligned();
                if (tickUpper % tickSpacing != 0) revert TickNotAligned();
            }
        }

        // Update all three atomically
        requiredTickLower = tickLower;
        requiredTickUpper = tickUpper;
        requiredFeeTier = feeTier;

        emit RequiredTickRangeAndFeeTierUpdated(tickLower, tickUpper, feeTier);
    }

    /// @notice Set required skim percentage (0 = any allowed)
    /// @param bps Required skim in basis points
    function setRequiredSkimBps(uint16 bps) external override onlyOwner {
        if (bps > MAX_SKIM_BPS) revert InvalidBps();
        uint16 old = requiredSkimBps;
        requiredSkimBps = bps;
        emit RequiredSkimBpsUpdated(old, bps);
    }

    /// @notice Set required creator allocation and max share to be sold atomically
    /// @param creatorBps Required creator allocation in basis points (0 = any allowed)
    /// @param soldBps Required max share to be sold in basis points (0 = any allowed)
    /// @dev Both must be set together since they have combined validation (sum <= 90%)
    function setRequiredCreatorAndSoldBps(
        uint16 creatorBps,
        uint16 soldBps
    ) external override onlyOwner {
        // Validate creator allocation against max
        if (creatorBps > MAX_CREATOR_ALLOCATION_BPS) revert InvalidBps();
        
        // Validate combined <= 90%
        if (creatorBps + soldBps > 9000) revert CombinedAllocationTooHigh();

        // Update both atomically
        requiredCreatorAllocationBps = creatorBps;
        requiredMaxShareToBeSoldBps = soldBps;

        emit RequiredCreatorAndSoldBpsUpdated(creatorBps, soldBps);
    }

    /// @notice Set required number of positions (0 = any allowed)
    /// @param count Required number of positions
    function setRequiredNumPositions(uint16 count) external override onlyOwner {
        if (count != 0 && (count < MIN_POSITIONS || count > MAX_POSITIONS)) revert InvalidPositionCount();
        uint16 old = requiredNumPositions;
        requiredNumPositions = count;
        emit RequiredNumPositionsUpdated(old, count);
    }

    /// @notice Set required vesting duration (0 = any allowed)
    /// @param duration Required vesting duration in seconds
    function setRequiredVestingDuration(uint256 duration) external override onlyOwner {
        if (duration != 0 && (duration < MIN_VESTING_DURATION || duration > MAX_VESTING_DURATION)) {
            revert InvalidDuration();
        }
        uint256 old = requiredVestingDuration;
        requiredVestingDuration = duration;
        emit RequiredVestingDurationUpdated(old, duration);
    }

    // ============ Streaming Recipients Functions ============

    /// @notice Get the number of protocol streaming recipients
    /// @return Number of recipients
    function getStreamingRecipientsCount() external view override returns (uint256) {
        return _streamingRecipients.length;
    }

    /// @notice Get a streaming recipient by index
    /// @param index Index in the recipients array
    /// @return The recipient at the given index
    function getStreamingRecipient(uint256 index) external view override returns (StreamingRecipient memory) {
        return _streamingRecipients[index];
    }

    /// @notice Get all protocol streaming recipients
    /// @return Array of all recipients
    function getStreamingRecipients() external view override returns (StreamingRecipient[] memory) {
        return _streamingRecipients;
    }

    /// @notice Get total bps allocated to protocol streaming recipients
    /// @return Total bps (creator gets 10000 - this value)
    function getStreamingRecipientsTotalBps() external view override returns (uint16) {
        return streamingRecipientsTotalBps;
    }

    /// @notice Set the protocol streaming recipients
    /// @param recipients Array of recipients with their bps shares
    /// @dev Total bps must be <= 10000.
    ///      Max 10 recipients.
    function setStreamingRecipients(StreamingRecipient[] calldata recipients) external override onlyOwner {
        if (streamingRecipientsLocked) revert StreamingRecipientsAreLocked();
        if (recipients.length > 10) revert TooManyStreamingRecipients();

        // Calculate total bps and validate
        uint16 totalBps = 0;
        for (uint256 i = 0; i < recipients.length; i++) {
            if (recipients[i].recipient == address(0)) revert ZeroAddress();
            if (recipients[i].bps == 0) revert InvalidBps();
            totalBps += recipients[i].bps;
        }

        // Total cannot exceed 100%
        if (totalBps > 10000) revert StreamingRecipientsTooHigh();

        // Clear and set new recipients
        delete _streamingRecipients;
        for (uint256 i = 0; i < recipients.length; i++) {
            _streamingRecipients.push(recipients[i]);
        }
        streamingRecipientsTotalBps = totalBps;

        emit StreamingRecipientsUpdated(totalBps);
    }

    /// @notice Permanently lock streaming recipients
    /// @dev Once called, streaming recipients cannot be changed. This is irreversible.
    function lockStreamingRecipients() external override onlyOwner {
        if (streamingRecipientsLocked) revert StreamingRecipientsAreLocked();
        streamingRecipientsLocked = true;
        emit StreamingRecipientsLocked();
    }
}
