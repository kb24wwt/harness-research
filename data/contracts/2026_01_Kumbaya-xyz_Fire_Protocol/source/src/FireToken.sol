// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title FireToken
/// @author Fire Protocol
/// @notice ERC20 token with skim hook, Permit2 support, and linear creator vesting
/// @dev This token is deployed by FireLaunch for each new token launch. It includes:
///      - Standard ERC20 functionality with EIP-2612 permit
///      - Infinite Permit2 approval for gasless trading
///      - Token-level skim hook that redirects a % of buys to FuelVault
///      - Linear vesting for the creator's direct allocation
///
/// ## Skim Hook
/// The skim hook intercepts token transfers FROM the pool (i.e., buys) and redirects
/// a configurable percentage (skimBps) to the FuelVault as fuel credits for the buyer.
/// This is disabled after graduation since the bonding curve is no longer active.
///
/// ```
/// User buys 100 tokens with 10% skim:
/// ├── User receives: 90 tokens
/// └── FuelVault receives: 10 tokens (credited to user)
/// ```
///
/// ## Creator Vesting
/// A portion of tokens is held by the token contract and vests linearly to the creator.
/// The creator can call releaseVested() to claim vested tokens at any time.
///
/// ## Token Ordering
/// The token address determines whether it's token0 or token1 in the V3 pool:
/// - isToken0 = tokenAddress < numeraireAddress
/// This affects price direction and graduation conditions.
///
interface IFuelVault {
    /// @notice Credit tokens to a user's fuel balance
    /// @param beneficiary User to receive the credit
    /// @param token Token address
    /// @param amount Amount to credit
    function deposit(address beneficiary, address token, uint256 amount) external;
}

contract FireToken is ERC20, ERC20Permit, ReentrancyGuard {
    // ============ Constants ============

    /// @notice Canonical Permit2 contract address (same on all EVM chains)
    /// @dev Permit2 enables gasless approvals and batch transfers
    address public constant PERMIT_2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // ============ Immutable State ============
    // Set once at deployment and cannot be changed

    /// @notice The Uniswap V3 pool address for this token
    /// @dev Used to detect buys (transfers FROM pool) for skim hook.
    ///      Set after deployment by FireLaunch once pool is created.
    address public pool;

    /// @notice The FuelVault contract that receives skimmed tokens
    /// @dev Skimmed tokens are credited to buyers as fuel
    address public immutable fuelVault;

    /// @notice The FireLaunch contract that deployed this token
    /// @dev Only FireLaunch can call setPool() and other privileged functions
    address public immutable fireLaunch;

    /// @notice The FireGraduator contract that graduates tokens
    /// @dev Only FireGraduator can call setGraduated()
    address public immutable graduator;

    /// @notice The Uniswap V3 NonfungiblePositionManager contract
    /// @dev Used to block LP additions during auction (pre-graduation)
    address public immutable nftPositionManager;

    /// @notice Percentage of buys to skim to FuelVault (basis points)
    /// @dev 1000 = 10%. Immutable per-token, set at launch.
    uint16 public immutable skimBps;

    /// @notice When vesting started (set at graduation, not deployment)
    /// @dev Zero until graduation, then set to block.timestamp
    uint256 public vestingStart;

    /// @notice How long tokens vest linearly (in seconds)
    uint256 public immutable vestingDuration;

    /// @notice Who receives the vested tokens (typically the creator)
    address public immutable vestingBeneficiary;

    /// @notice Total amount of tokens subject to vesting
    uint256 public immutable vestingTotal;

    // ============ Mutable State ============

    /// @notice Whether the token has graduated (disables skim hook)
    /// @dev Set to true by FireGraduator during graduation
    bool public graduated;

    /// @notice Amount of vested tokens already released to the beneficiary
    uint256 public vestingReleased;

    /// @notice Temporary bypass flag for skim
    /// @dev Used by graduator during claimFees to prevent skim on fee collection
    bool public bypass;

    // ============ Events ============

    /// @notice Emitted when tokens are skimmed during a buy
    /// @param buyer Address buying tokens
    /// @param amount Amount skimmed to FuelVault
    event Skimmed(address indexed buyer, uint256 amount);

    /// @notice Emitted when vested tokens are released to beneficiary
    /// @param beneficiary Recipient of vested tokens
    /// @param amount Amount released
    event VestingReleased(address indexed beneficiary, uint256 amount);

    /// @notice Emitted when token graduates (skim disabled)
    event Graduated();

    // ============ Errors ============

    /// @notice Thrown when non-FireLaunch tries to call privileged function
    error OnlyFireLaunch();

    /// @notice Thrown when non-Graduator tries to call graduator-only functions
    error OnlyGraduator();

    /// @notice Thrown when non-beneficiary tries to release vesting
    error NotBeneficiary();

    /// @notice Thrown when there's nothing to release
    error NothingToRelease();

    /// @notice Thrown when pool is already set
    error PoolAlreadySet();

    /// @notice Thrown when address is zero
    error ZeroAddress();

    /// @notice Thrown when graduation already occured
    error AlreadyGraduated();

    /// @notice Thrown when NFTPositionManager tries to add liquidity pre-graduation
    error LiquidityBlockedDuringAuction();

    // ============ Constructor ============

    /// @notice Deploy a new FireToken
    /// @param name_ Token name (e.g., "Fire Meme Token")
    /// @param symbol_ Token symbol (e.g., "FIREMEME")
    /// @param totalSupply_ Total token supply to mint
    /// @param fuelVault_ FuelVault contract address
    /// @param fireLaunch_ FireLaunch contract address
    /// @param graduator_ FireGraduator contract address
    /// @param nftPositionManager_ Uniswap V3 NonfungiblePositionManager address
    /// @param skimBps_ Skim percentage in basis points
    /// @param vestingDuration_ Vesting duration in seconds
    /// @param vestingBeneficiary_ Address to receive vested tokens
    /// @param vestingTotal_ Amount of tokens to vest
    /// @param recipient_ Address to receive non-vested tokens (FireLaunch)
    /// @dev Mints vestingTotal to this contract (for vesting) and remainder to recipient.
    ///      Pool is set separately via setPool() after pool creation.
    constructor(
        string memory name_,
        string memory symbol_,
        uint256 totalSupply_,
        address fuelVault_,
        address fireLaunch_,
        address graduator_,
        address nftPositionManager_,
        uint16 skimBps_,
        uint256 vestingDuration_,
        address vestingBeneficiary_,
        uint256 vestingTotal_,
        address recipient_
    ) ERC20(name_, symbol_) ERC20Permit(name_) {
        fuelVault = fuelVault_;
        fireLaunch = fireLaunch_;
        graduator = graduator_;
        nftPositionManager = nftPositionManager_;
        skimBps = skimBps_;

        // vestingStart is set at graduation, not deployment
        vestingDuration = vestingDuration_;
        vestingBeneficiary = vestingBeneficiary_;
        vestingTotal = vestingTotal_;

        // Mint vested portion to this contract
        if (vestingTotal_ > 0) {
            _mint(address(this), vestingTotal_);
        }

        // Mint remainder to recipient (typically FireLaunch for pool positions)
        if (totalSupply_ > vestingTotal_) {
            _mint(recipient_, totalSupply_ - vestingTotal_);
        }
    }

    /// @notice Set the pool address (can only be called once by FireLaunch)
    /// @param pool_ The Uniswap V3 pool address
    /// @dev Called by FireLaunch after pool creation. Required for skim to work.
    function setPool(address pool_) external {
        if (msg.sender != fireLaunch) revert OnlyFireLaunch();
        if (pool != address(0)) revert PoolAlreadySet();
        if (pool_ == address(0)) revert ZeroAddress();
        pool = pool_;
    }

    // ============ ERC20 Overrides ============

    /// @notice Override allowance to return infinite for Permit2
    /// @param owner Token owner
    /// @param spender Address to check allowance for
    /// @return Allowance amount (type(uint256).max for Permit2)
    /// @dev This enables gasless trading via Permit2 without explicit approval
    function allowance(address owner, address spender) public view override returns (uint256) {
        if (spender == PERMIT_2) {
            return type(uint256).max;
        }
        return super.allowance(owner, spender);
    }

    /// @notice Internal transfer hook with skim logic
    /// @param from Sender address
    /// @param to Recipient address
    /// @param value Amount being transferred
    /// @dev Intercepts transfers FROM the pool (buys) and skims a percentage to FuelVault.
    ///      The skimmed tokens are credited to the buyer in FuelVault as fuel.
    ///
    /// ## Skim Logic
    /// ```
    /// if (!graduated && !bypass && pool != address(0) && from == pool && skimBps > 0):
    ///     skimAmount = value * skimBps / 10000
    ///     Transfer (value - skimAmount) to buyer
    ///     Transfer skimAmount to FuelVault
    ///     Credit buyer in FuelVault with skimAmount
    /// ```
    ///
    /// ## Why Only FROM Pool?
    /// - Transfers FROM pool = user is BUYING tokens
    /// - Transfers TO pool = user is SELLING tokens (no skim on sells)
    /// - We only want to skim on buys to reward early buyers with fuel credits
    ///
    /// ## Why Bypass?
    /// - The graduator collects tokens from the pool during pre-graduation fee claims
    /// - Calls are made by the pool (msg.sender == pool) and should not trigger skim
    function _update(address from, address to, uint256 value) internal override {
        // Block LP additions from NFTPositionManager during auction
        // This prevents the skim credit attribution issue where credits go to the manager instead of the user
        if (!graduated && pool != address(0) && to == pool && msg.sender == nftPositionManager) {
            revert LiquidityBlockedDuringAuction();
        }

        // Only skim on:
        // 1. Pre-graduation (graduated == false)
        // 2. Pool is set (pool != address(0)) - prevents skim during constructor mints
        // 3. Buys (from == pool) - transfers FROM pool means user is buying
        // 4. Skim is configured (skimBps > 0)
        // 5. Not bypassed - graduator sets bypass during fee collection
        if (!graduated && !bypass && pool != address(0) && from == pool && skimBps > 0) {
            uint256 skimAmount = (value * skimBps) / 10000;

            if (skimAmount > 0) {
                // Transfer the non-skimmed portion to the buyer
                super._update(from, to, value - skimAmount);

                // Transfer the skimmed portion to FuelVault
                super._update(from, fuelVault, skimAmount);

                // Credit the buyer in FuelVault with the skimmed tokens
                // This makes the skimmed tokens available as "fuel" for the buyer
                IFuelVault(fuelVault).deposit(to, address(this), skimAmount);

                emit Skimmed(to, skimAmount);
                return;
            }
        }

        // Normal transfer (no skim)
        super._update(from, to, value);
    }

    // ============ Graduation ============

    /// @notice Mark the token as graduated (disables skim hook, starts vesting)
    /// @dev Can only be called by FireGraduator during the graduation process.
    ///      After graduation, the bonding curve is complete and skim is disabled.
    ///      Also starts the vesting clock for creator tokens.
    function setGraduated() external {
        if (msg.sender != graduator) revert OnlyGraduator();
        if (graduated) revert AlreadyGraduated();

        graduated = true;
        vestingStart = block.timestamp;
        emit Graduated();
    }

    /// @notice Temporarily bypass skim for fee collection operations
    /// @param enabled True to enable bypass, false to disable
    /// @dev Can only be called by graduator.
    ///      Used during claimFees() to prevent skim on fee collection (pool is msg.sender, not graduator).
    function setBypass(bool enabled) external {
        if (msg.sender != graduator) revert OnlyGraduator();
        if (graduated) revert AlreadyGraduated();

        bypass = enabled;
    }

    // ============ Vesting ============

    /// @notice Calculate how many tokens have vested so far
    /// @return Total amount vested (may include already-released tokens)
    /// @dev Linear vesting: vested = vestingTotal * min(elapsed, duration) / duration
    ///      Returns 0 before graduation (vestingStart == 0)
    function vestedAmount() public view returns (uint256) {
        // Before graduation, nothing is vested
        if (vestingStart == 0) return 0;

        if (vestingDuration == 0) {
            // No vesting period = fully vested immediately at graduation
            return vestingTotal;
        }

        uint256 elapsed = block.timestamp - vestingStart;
        if (elapsed >= vestingDuration) {
            // Fully vested
            return vestingTotal;
        }

        // Linear vesting
        return (vestingTotal * elapsed) / vestingDuration;
    }

    /// @notice Calculate how many tokens are available to release now
    /// @return Amount that can be released
    function releasableAmount() public view returns (uint256) {
        return vestedAmount() - vestingReleased;
    }

    /// @notice Release vested tokens to the beneficiary
    /// @dev Can only be called by the vesting beneficiary.
    ///      Transfers all currently releasable tokens to the beneficiary.
    ///
    /// ## Example
    /// ```
    /// vestingTotal = 100 tokens
    /// vestingDuration = 365 days
    /// After 182.5 days:
    ///   vestedAmount() = 50 tokens
    ///   If vestingReleased = 20, then releasableAmount() = 30
    /// ```
    function releaseVested() external nonReentrant {
        if (msg.sender != vestingBeneficiary) revert NotBeneficiary();

        uint256 releasable = releasableAmount();
        if (releasable == 0) revert NothingToRelease();

        vestingReleased += releasable;
        _transfer(address(this), vestingBeneficiary, releasable);

        emit VestingReleased(vestingBeneficiary, releasable);
    }

    // ============ View Functions ============

    /// @notice Get the remaining unvested tokens
    /// @return Amount still locked in vesting
    function unvestedAmount() external view returns (uint256) {
        return vestingTotal - vestedAmount();
    }

    /// @notice Get the total tokens released to beneficiary so far
    /// @return Total released amount
    function totalReleased() external view returns (uint256) {
        return vestingReleased;
    }

    /// @notice Check if vesting is complete
    /// @return True if all tokens have vested
    function vestingComplete() external view returns (bool) {
        return vestedAmount() >= vestingTotal;
    }
}
