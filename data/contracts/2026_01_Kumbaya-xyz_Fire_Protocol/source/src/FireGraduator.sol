// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IFireRegistry } from "./interfaces/IFireRegistry.sol";
import { IFireLaunch } from "./interfaces/IFireLaunch.sol";
import { FireToken } from "./FireToken.sol";
import { IFuelVault } from "./interfaces/IFuelVault.sol";
import { IFireStream } from "./interfaces/IFireStream.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { PositionLib } from "./libraries/PositionLib.sol";
import { IUniswapV3Pool, INonfungiblePositionManager } from "./interfaces/IUniswapV3.sol";

/// @title FireGraduator
/// @author Fire Protocol
/// @notice Handles position creation, fee collection, and graduation for Fire tokens
/// @dev Owns all bonding curve positions directly (not as NFTs) for gas efficiency
///
/// ## Overview
/// This contract manages the full lifecycle of bonding curve positions:
/// 1. **Position Creation** - Called by FireLaunch during ignite() to create positions
/// 2. **Fee Collection** - Anyone can call claimFees() to collect accumulated LP fees
/// 3. **Graduation** - When price reaches target, consolidates into full-range NFT
///
/// ## Position Ownership
/// FireGraduator owns all bonding curve positions directly in the V3 pool.
/// This is more gas-efficient than using NFTs and allows direct burn/collect.
/// Position key: keccak256(abi.encodePacked(address(this), tickLower, tickUpper))
///
/// ## Fee Distribution (Pre-graduation & At Graduation)
/// ```
/// LP Fees collected from bonding curve positions:
/// ├── Fire Treasury: graduationFeeBps % (e.g., 5%)
/// └── Integrator:    remainder (e.g., 95%)
/// ```
///
/// ## Graduation Flow
/// ```
/// 1. Price reaches graduation tick (checked via canGraduate())
/// 2. Anyone calls recordGraduationCondition() on FireLaunch to start grace period
/// 3. Guardian calls graduate() immediately, OR anyone after grace period
/// 4. All bonding curve positions are burned, fees collected
/// 5. Fees distributed to Fire treasury + integrator
/// 6. Remaining liquidity minted as full-range NFT
/// 7. NFT transferred to FireStream for perpetual fee distribution
/// 8. FuelVault notified (starts burn countdown for unclaimed credits)
/// 9. FireToken's skim hook disabled (no more fuel credits from trades)
/// ```
///
/// ## Access Control
/// - createPositions(): Only callable by FireLaunch
/// - claimFees(): Anyone can call
/// - graduate(): Guardian immediately, others after grace period
///
/// ## Security Considerations
/// - Uses ReentrancyGuard for all external functions
/// - Reads launch state from FireLaunch (source of truth)
/// - Only modifies FireLaunch state through authorized functions
contract FireGraduator is ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // ============ Structs ============

    /// @notice A bonding curve position owned by this contract
    struct Position {
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    // ============ Immutable State ============

    /// @notice FireRegistry for protocol configuration
    IFireRegistry public immutable registry;

    /// @notice FireLaunch contract
    IFireLaunch public immutable launch;

    /// @notice Uniswap V3 NFT Position Manager
    INonfungiblePositionManager public immutable nftManager;

    /// @notice FuelVault for fuel credit management
    IFuelVault public immutable fuelVault;

    /// @notice FireStream for post-graduation fee streaming
    IFireStream public immutable stream;

    // ============ State ============

    /// @notice Mapping of token address to positions
    mapping(address => Position[]) public positions;

    // ============ Events ============

    event PositionCreated(
        address indexed token,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    );
    event FeesClaimed(address indexed token, uint256 fees0, uint256 fees1);

    // ============ Errors ============

    error AlreadyGraduated();
    error ConditionNotMet();
    error GracePeriodNotElapsed();
    error OnlyFireLaunch();
    error OnlyOwner();
    error InvalidCallback();

    // ============ Constructor ============

    constructor(
        IFireRegistry registry_,
        IFireLaunch launch_,
        INonfungiblePositionManager nftManager_,
        IFuelVault fuelVault_,
        IFireStream stream_
    ) {
        registry = registry_;
        launch = launch_;
        nftManager = nftManager_;
        fuelVault = fuelVault_;
        stream = stream_;
    }

    // ============ Position Creation ============

    /// @notice Create bonding curve positions for a token launch
    /// @param token Token address
    /// @param pool V3 pool address
    /// @param tickLower Lower tick of bonding curve range
    /// @param tickUpper Upper tick of bonding curve range
    /// @param tickSpacing Pool tick spacing
    /// @param isToken0 Whether token is token0 in the pool
    /// @param numPositions Number of positions to create
    /// @param tokensToSell Amount of tokens for bonding curve positions
    /// @param tailTokens Amount of tokens for tail position
    /// @dev Only callable by FireLaunch during ignite(). Tokens must already be
    ///      transferred to this contract before calling.
    function createPositions(
        address token,
        address pool,
        int24 tickLower,
        int24 tickUpper,
        int24 tickSpacing,
        bool isToken0,
        uint16 numPositions,
        uint256 tokensToSell,
        uint256 tailTokens
    ) external nonReentrant {
        if (msg.sender != address(launch)) revert OnlyFireLaunch();

        // Create bonding curve positions and track actual consumption
        uint256 tokensConsumed = _createBondingCurvePositions(
            token,
            pool,
            tickLower,
            tickUpper,
            tickSpacing,
            isToken0,
            numPositions,
            tokensToSell
        );

        // Add any leftover dust to tail tokens (prevents tokens getting stuck)
        uint256 leftover = tokensToSell - tokensConsumed;
        uint256 effectiveTailTokens = tailTokens + leftover;

        // Create tail position
        int24 graduationTick = isToken0 ? tickUpper : tickLower;
        _createTailPosition(
            token,
            pool,
            graduationTick,
            tickSpacing,
            isToken0,
            effectiveTailTokens
        );
    }

    /// @notice Create bonding curve positions
    /// @dev Each position extends from its starting tick to the graduation tick.
    ///      As price moves toward graduation, it exits positions one by one,
    ///      reducing available liquidity (bonding curve effect).
    /// @return tokensConsumed Actual tokens used (may be less than tokensToSell due to rounding)
    function _createBondingCurvePositions(
        address token,
        address pool,
        int24 tickLower,
        int24 tickUpper,
        int24 tickSpacing,
        bool isToken0,
        uint16 numPositions,
        uint256 tokensToSell
    ) internal returns (uint256 tokensConsumed) {
        // Track balance before minting positions
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));

        // closeTick is where bonding curve starts (current price)
        // farTick is graduation tick (where bonding curve ends)
        int24 closeTick = isToken0 ? tickLower : tickUpper;
        int24 farTick = isToken0 ? tickUpper : tickLower;
        uint256 perPosition = PositionLib.tokensPerPosition(tokensToSell, numPositions);

        for (uint256 i = 0; i < numPositions; i++) {
            // Calculate position ticks - each position extends from startingTick to farTick
            (int24 posTickLower, int24 posTickUpper) = PositionLib.calculatePositionTicks(
                i,
                numPositions,
                closeTick,
                farTick,
                tickSpacing,
                isToken0
            );

            // Skip invalid positions
            if (posTickLower >= posTickUpper) continue;

            // Pre-compute liquidity from token amount
            uint128 liquidity = PositionLib.calculateLiquidity(
                posTickLower,
                posTickUpper,
                isToken0,
                perPosition
            );

            // Skip if liquidity is zero (position too small)
            if (liquidity == 0) continue;

            // Mint position with pre-computed liquidity
            IUniswapV3Pool(pool).mint(
                address(this),
                posTickLower,
                posTickUpper,
                liquidity,
                abi.encode(token, isToken0, perPosition)
            );

            // Store position
            positions[token].push(Position({
                tickLower: posTickLower,
                tickUpper: posTickUpper,
                liquidity: liquidity
            }));

            emit PositionCreated(token, posTickLower, posTickUpper, liquidity);
        }

        // Calculate actual tokens consumed from balance difference
        tokensConsumed = balanceBefore - IERC20(token).balanceOf(address(this));
    }

    /// @notice Create tail position for post-graduation liquidity
    /// @dev Tail position extends from graduation tick to max/min tick.
    function _createTailPosition(
        address token,
        address pool,
        int24 graduationTick,
        int24 tickSpacing,
        bool isToken0,
        uint256 tailTokens
    ) internal {
        (int24 tailTickLower, int24 tailTickUpper) = PositionLib.calculateTailTicks(
            graduationTick,
            tickSpacing,
            isToken0
        );

        if (tailTickLower >= tailTickUpper) return;

        // Get sqrt price at graduation tick for tail liquidity calculation
        uint160 sqrtPriceAtTail = TickMath.getSqrtPriceAtTick(graduationTick);

        // Pre-compute liquidity for tail position (asset only, no reserves at creation)
        uint128 liquidity = PositionLib.calculateTailLiquidity(
            tailTickLower,
            tailTickUpper,
            sqrtPriceAtTail,
            isToken0,
            tailTokens,
            0 // No reserve tokens at creation
        );

        // Skip if liquidity is zero
        if (liquidity == 0) return;

        // Mint tail position
        // Note: No try/catch - if mint fails, the entire launch reverts.
        // Tail position is critical for post-graduation liquidity.
        IUniswapV3Pool(pool).mint(
            address(this),
            tailTickLower,
            tailTickUpper,
            liquidity,
            abi.encode(token, isToken0, tailTokens)
        );

        positions[token].push(Position({
            tickLower: tailTickLower,
            tickUpper: tailTickUpper,
            liquidity: liquidity
        }));

        emit PositionCreated(token, tailTickLower, tailTickUpper, liquidity);
    }

    // ============ V3 Callback ============

    /// @notice Callback for V3 pool mint
    /// @dev Called by the pool during mint(). Transfers owed tokens to the pool.
    function uniswapV3MintCallback(
        uint256 amount0Owed,
        uint256 amount1Owed,
        bytes calldata data
    ) external {
        (address token,,) = abi.decode(data, (address, bool, uint256));
        IFireLaunch.LaunchState memory state = launch.getLaunchState(token);
        if (msg.sender != state.pool) revert InvalidCallback();

        if (amount0Owed > 0) {
            address token0 = IUniswapV3Pool(state.pool).token0();
            IERC20(token0).safeTransfer(msg.sender, amount0Owed);
        }
        if (amount1Owed > 0) {
            address token1 = IUniswapV3Pool(state.pool).token1();
            IERC20(token1).safeTransfer(msg.sender, amount1Owed);
        }
    }

    // ============ Fee Collection ============

    /// @notice Collect accumulated LP fees from bonding curve positions
    /// @param token Token address to collect fees for
    /// @dev Anyone can call this - fees are distributed to treasury and integrator.
    ///      This is useful for:
    ///      1. Integrators wanting to claim their share before graduation
    ///      2. Keeping fee accounting up to date
    ///
    ///      Flow:
    ///      1. Enable bypass on token (prevents skim during fee collection)
    ///      2. For each position, "poke" the pool (burn 0 liquidity) to update fee accounting
    ///      3. Collect fees to this contract (returns collected amounts)
    ///      4. Disable bypass
    ///      5. Distribute: treasury gets graduationFeeBps%, integrator gets remainder
    function claimFees(address token) external nonReentrant {
        IFireLaunch.LaunchState memory state = launch.getLaunchState(token);
        if (state.graduated) revert AlreadyGraduated();

        Position[] storage tokenPositions = positions[token];

        uint256 totalFees0;
        uint256 totalFees1;

        // Enable bypass to prevent skim during fee collection
        FireToken(token).setBypass(true);

        for (uint256 i = 0; i < tokenPositions.length; i++) {
            Position storage pos = tokenPositions[i];

            // Poke to update fee accounting (burn 0)
            IUniswapV3Pool(state.pool).burn(pos.tickLower, pos.tickUpper, 0);

            // Collect fees directly - use return values instead of reading positions mapping
            (uint128 collected0, uint128 collected1) = IUniswapV3Pool(state.pool).collect(
                address(this),
                pos.tickLower,
                pos.tickUpper,
                type(uint128).max,
                type(uint128).max
            );
            totalFees0 += collected0;
            totalFees1 += collected1;
        }

        // Disable bypass
        FireToken(token).setBypass(false);

        if (totalFees0 > 0 || totalFees1 > 0) {
            _distributeFees(state, totalFees0, totalFees1);
            emit FeesClaimed(token, totalFees0, totalFees1);
        }
    }

    // ============ Graduation ============

    /// @notice Check if a token can graduate
    /// @param token Token address to check
    /// @return True if graduation conditions are met
    /// @dev Returns true if EITHER:
    ///      1. Price reached graduation tick, OR
    ///      2. Force graduation delay (6 months) has elapsed since launch
    ///
    ///      Graduation tick interpretation depends on token ordering:
    ///      - If token is token0: price increases as tick increases, so graduate when tick >= graduationTick
    ///      - If token is token1: price increases as tick decreases, so graduate when tick <= graduationTick
    function canGraduate(address token) public view returns (bool) {
        IFireLaunch.LaunchState memory state = launch.getLaunchState(token);
        if (state.graduated) return false;

        // Force graduation after delay (6 months)
        if (block.timestamp >= state.createdAt + registry.forceGraduationDelay()) {
            return true;
        }

        // Normal graduation via price
        (, int24 currentTick,,,,,) = IUniswapV3Pool(state.pool).slot0();

        return state.isToken0
            ? currentTick >= state.graduationTick
            : currentTick <= state.graduationTick;
    }

    /// @notice Graduate a token - consolidate bonding curve into full-range NFT
    /// @param token Token address to graduate
    /// @dev Access control:
    ///      - Guardian: Can graduate immediately when canGraduate() returns true
    ///      - Anyone else: Must wait for grace period after condition was recorded
    ///
    ///      The grace period gives the guardian time to graduate first (they may want
    ///      to batch multiple graduations or time it strategically). After the grace
    ///      period, anyone can graduate to ensure the protocol doesn't get stuck.
    ///
    ///      This function:
    ///      1. Burns all bonding curve positions
    ///      2. Collects and distributes accumulated fees
    ///      3. Mints a full-range NFT with remaining liquidity
    ///      4. Transfers NFT to FireStream for perpetual fee distribution
    ///      5. Notifies FuelVault to start burn countdown
    ///      6. Disables skim hook on the token
    function graduate(address token) external nonReentrant whenNotPaused {
        IFireLaunch.LaunchState memory state = launch.getLaunchState(token);
        if (state.graduated) revert AlreadyGraduated();

        // Check if force graduation is available (6 months elapsed)
        bool forceGraduationAvailable = block.timestamp >= state.createdAt + registry.forceGraduationDelay();

        // Access control (bypassed for guardian and force graduation)
        bool isGuardian = msg.sender == registry.guardian();
        if (!isGuardian && !forceGraduationAvailable) {
            // Normal graduation requires grace period to have elapsed
            if (state.graduationConditionMetAt == 0) revert ConditionNotMet();
            if (block.timestamp < state.graduationConditionMetAt + registry.gracePeriodDuration()) {
                revert GracePeriodNotElapsed();
            }
        }

        // Verify condition still met
        if (!canGraduate(token)) revert ConditionNotMet();

        // Execute graduation
        _graduate(token, state);
    }

    /// @notice Internal graduation logic - burns positions and creates full-range NFT
    /// @param token Token address being graduated
    /// @param state Cached launch state (avoids re-reading from storage)
    /// @dev This is the core graduation logic, separated for clarity:
    ///
    ///      Phase 1: Burn & Collect
    ///      - Loop through all bonding curve positions
    ///      - Burn each position's liquidity
    ///      - Collect principal + fees
    ///      - Track fees separately for distribution
    ///
    ///      Phase 2: Fee Distribution
    ///      - Fire treasury gets graduationFeeBps% of fees
    ///      - Integrator gets remainder
    ///
    ///      Phase 3: Full-Range NFT
    ///      - Mint NFT with MIN_TICK to MAX_TICK range
    ///      - This captures all remaining liquidity
    ///      - Any dust goes to integrator
    ///
    ///      Phase 4: Finalization
    ///      - Transfer NFT to FireStream
    ///      - Register beneficiaries with FireStream
    ///      - Notify FuelVault (starts burn countdown)
    ///      - Disable skim hook on token
    ///      - Update state in FireLaunch
    function _graduate(address token, IFireLaunch.LaunchState memory state) internal {
        Position[] storage tokenPositions = positions[token];

        uint256 totalPrincipal0;
        uint256 totalPrincipal1;
        uint256 totalFees0;
        uint256 totalFees1;

        // Disable skim hook
        FireToken(token).setGraduated();

        // Burn all positions and collect
        for (uint256 i = 0; i < tokenPositions.length; i++) {
            Position storage pos = tokenPositions[i];

            // Burn and collect
            (uint256 principal0, uint256 principal1) = IUniswapV3Pool(state.pool).burn(
                pos.tickLower,
                pos.tickUpper,
                pos.liquidity
            );

            (uint128 collected0, uint128 collected1) = IUniswapV3Pool(state.pool).collect(
                address(this),
                pos.tickLower,
                pos.tickUpper,
                type(uint128).max,
                type(uint128).max
            );

            totalPrincipal0 += principal0;
            totalPrincipal1 += principal1;
            totalFees0 += collected0 - principal0;
            totalFees1 += collected1 - principal1;
        }

        // Distribute fees
        if (totalFees0 > 0 || totalFees1 > 0) {
            _distributeFees(state, totalFees0, totalFees1);
        }

        // Mint full-range NFT using tracked principal (avoids balance contamination)
        address token0 = IUniswapV3Pool(state.pool).token0();
        address token1 = IUniswapV3Pool(state.pool).token1();

        IERC20(token0).approve(address(nftManager), totalPrincipal0);
        IERC20(token1).approve(address(nftManager), totalPrincipal1);

        // Mint full-range NFT directly to FireStream (saves a transfer)
        // Use TickMath helpers to get valid tick bounds (rounds inward to stay within MIN/MAX_TICK)
        (uint256 nftId,, uint256 amount0Used, uint256 amount1Used) = nftManager.mint(INonfungiblePositionManager.MintParams({
            token0: token0,
            token1: token1,
            fee: state.feeTier,
            tickLower: TickMath.minUsableTick(state.tickSpacing),
            tickUpper: TickMath.maxUsableTick(state.tickSpacing),
            amount0Desired: totalPrincipal0,
            amount1Desired: totalPrincipal1,
            amount0Min: 0,
            amount1Min: 0,
            recipient: address(stream),
            deadline: block.timestamp
        }));

        // Calculate dust precisely from what wasn't used (more accurate than balanceOf)
        uint256 dust0 = totalPrincipal0 - amount0Used;
        uint256 dust1 = totalPrincipal1 - amount1Used;
        if (dust0 > 0) IERC20(token0).safeTransfer(registry.integrator(), dust0);
        if (dust1 > 0) IERC20(token1).safeTransfer(registry.integrator(), dust1);

        // Register with FireStream (creator for fee streaming)
        stream.receiveNFT(token, nftId, state.creator);

        // Notify FuelVault
        fuelVault.onGraduated(token);

        // Update state in FireLaunch
        launch.setGraduated(token, nftId);
    }

    // ============ Fee Distribution ============

    /// @notice Distribute collected fees between Fire treasury and integrator
    /// @param state Launch state containing fee configuration and pool address
    /// @param fees0 Amount of token0 fees to distribute
    /// @param fees1 Amount of token1 fees to distribute
    /// @dev Fee split uses graduationFeeBps snapshot from token creation time.
    ///      This prevents governance attacks where fees could be changed right before graduation.
    ///
    ///      Example with graduationFeeBps = 500 (5%):
    ///      - fees0 = 1000 WETH
    ///      - Fire treasury gets: 1000 * 500 / 10000 = 50 WETH
    ///      - Integrator gets: 1000 - 50 = 950 WETH
    function _distributeFees(IFireLaunch.LaunchState memory state, uint256 fees0, uint256 fees1) internal {
        address treasury = registry.treasury();
        address integrator = registry.integrator();

        address token0 = IUniswapV3Pool(state.pool).token0();
        address token1 = IUniswapV3Pool(state.pool).token1();

        // Fire gets graduationFeeBps %
        uint256 fireFees0 = (fees0 * state.graduationFeeBps) / 10000;
        uint256 fireFees1 = (fees1 * state.graduationFeeBps) / 10000;

        // Integrator gets remainder
        uint256 integratorFees0 = fees0 - fireFees0;
        uint256 integratorFees1 = fees1 - fireFees1;

        // Transfer
        if (fireFees0 > 0) IERC20(token0).safeTransfer(treasury, fireFees0);
        if (fireFees1 > 0) IERC20(token1).safeTransfer(treasury, fireFees1);
        if (integratorFees0 > 0) IERC20(token0).safeTransfer(integrator, integratorFees0);
        if (integratorFees1 > 0) IERC20(token1).safeTransfer(integrator, integratorFees1);
    }

    // ============ View Functions ============

    /// @notice Get positions for a token
    /// @param token Token address
    /// @return Array of positions
    function getPositions(address token) external view returns (Position[] memory) {
        return positions[token];
    }

    /// @notice Get position count for a token
    /// @param token Token address
    /// @return Number of positions
    function getPositionCount(address token) external view returns (uint256) {
        return positions[token].length;
    }

    // ============ Pause Functions ============

    /// @notice Pause the contract (owner only)
    /// @dev Pauses graduate() to prevent graduations.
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
