// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { SignatureChecker } from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import { IFireRegistry } from "./interfaces/IFireRegistry.sol";

/// @title FuelVault
/// @author Fire Protocol
/// @notice Credit system for fuel gifts with liquid/vested buckets and burn countdown
/// @dev Manages fuel credits that accumulate from token skim and creator allocations.
///      Supports EIP-712 signed gift permits for gasless gift transactions.
///
/// ## Overview
/// FuelVault receives tokens via the skim hook on FireToken and credits them to users.
/// Users can then "gift" their credits to creators, which splits into liquid and vested buckets.
///
/// ## Credit Flow
/// ```
/// 1. TOKEN PURCHASE (skim)
///    └── FireToken._update() detects buy
///    └── Transfers skimAmount to FuelVault
///    └── Calls deposit(buyer, token, amount)
///        └── credits[buyer][token] += amount
///
/// 2. GIFT TO CREATOR (user or guardian-relayed)
///    └── gift() or giftWithSig()
///        └── credits[user][token] -= amount
///        └── Split by fuelVestedBps:
///            ├── creatorBuckets[creator][token].vested += vestedPortion
///            └── creatorBuckets[creator][token].liquid += liquidPortion
///
/// 3. GRADUATION (called by FireGraduator)
///    └── onGraduated(token)
///        └── graduated[token] = true
///        └── burnTime[token] = block.timestamp + burnCountdownDuration
///        └── All vested buckets become unlockable
///
/// 4. CREATOR WITHDRAWAL
///    └── withdraw(token)
///        └── If graduated && !unlocked: vested → liquid (one-time)
///        └── Transfers liquid to creator
///
/// 5. BURN (after countdown)
///    └── executeBurn(token)
///        └── Burns unclaimed credits (not in creator buckets)
/// ```
///
/// ## EIP-712 Gift Signatures
/// The guardian can relay gift transactions on behalf of users using signed messages.
/// This enables gasless gifting for users.
///
contract FuelVault is ReentrancyGuard, Pausable, EIP712 {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    /// @notice EIP-712 typehash for GiftPermit
    bytes32 public constant GIFT_PERMIT_TYPEHASH = keccak256(
        "GiftPermit(address user,address creator,address token,uint256 amount,uint256 deadline,uint256 nonce)"
    );

    // ============ Immutable State ============

    /// @notice FireRegistry for protocol configuration
    IFireRegistry public immutable registry;

    // ============ Settable State (one-time) ============

    /// @notice FireGraduator contract (for onGraduated access)
    address public graduator;

    // ============ State ============

    /// @notice User credits per token: user => token => amount
    /// @dev Credits are deposited via skim and can be gifted to creators
    mapping(address => mapping(address => uint256)) internal credits;

    /// @notice Total credits per token (for burn calculation)
    mapping(address => uint256) public totalCredits;

    /// @notice Creator buckets per token: creator => token => bucket
    mapping(address => mapping(address => CreatorBucket)) public creatorBuckets;

    /// @notice Total tokens in creator buckets per token (protected from burn)
    mapping(address => uint256) public totalInBuckets;

    /// @notice Gift nonces for EIP-712 replay protection
    mapping(address => uint256) public giftNonces;

    /// @notice Whether each token has graduated
    mapping(address => bool) public graduated;

    /// @notice Timestamp when burn countdown completes (0 = not started)
    mapping(address => uint256) public burnTime;

    /// @notice Whether burn has been executed for each token
    mapping(address => bool) public burnExecuted;

    // ============ Structs ============

    /// @notice Creator's token bucket with liquid and vested portions
    /// @param liquid Immediately withdrawable tokens
    /// @param vested Locked tokens that unlock at graduation
    /// @param unlocked Whether vested has been moved to liquid post-graduation
    struct CreatorBucket {
        uint128 liquid;
        uint128 vested;
        bool unlocked;
    }

    /// @notice EIP-712 gift permit for gasless gifting
    /// @param user Signer (credit holder)
    /// @param creator Gift recipient
    /// @param token Token address
    /// @param amount Credit amount to gift
    /// @param deadline Signature expiry timestamp
    /// @param nonce Replay protection nonce
    struct GiftPermit {
        address user;
        address creator;
        address token;
        uint256 amount;
        uint256 deadline;
        uint256 nonce;
    }

    // ============ Events ============

    /// @notice Emitted when credits are deposited (from skim or creator allocation)
    event Deposited(address indexed user, address indexed token, uint256 amount);

    /// @notice Emitted when user gifts credits to creator
    event Gifted(address indexed user, address indexed creator, address indexed token, uint256 amount);

    /// @notice Emitted when creator withdraws liquid tokens
    event Withdrawn(address indexed creator, address indexed token, uint256 amount);

    /// @notice Emitted when vested tokens are unlocked at graduation
    event VestedUnlocked(address indexed creator, address indexed token, uint256 amount);

    /// @notice Emitted when token graduates
    event TokenGraduated(address indexed token, uint256 burnTime);

    /// @notice Emitted when unclaimed credits are burned
    event CreditsBurned(address indexed token, uint256 amount);

    // ============ Errors ============

    error OnlyGraduator();
    error InsufficientCredits();
    error InsufficientLiquid();
    error InsufficientDeposit();
    error AmountTooSmall();
    error InvalidSignature();
    error PermitExpired();
    error InvalidNonce();
    error NotGraduated();
    error BurnNotReady();
    error AlreadyBurned();
    error TokenBurned();
    error ZeroAddress();
    error ZeroAmount();
    error OnlyOwner();
    error OnlyGuardian();
    error GraduatorAlreadySet();
    error SelfGiftNotAllowed();

    // ============ Constructor ============

    /// @notice Deploy the FuelVault
    /// @param registry_ FireRegistry for configuration
    constructor(
        IFireRegistry registry_
    ) EIP712("FuelVault", "1") {
        registry = registry_;
    }

    // ============ Admin ============

    /// @notice Set the graduator address (one-time only)
    /// @param graduator_ FireGraduator contract address
    /// @dev Can only be called once by registry owner
    function setGraduator(address graduator_) external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        if (graduator != address(0)) revert GraduatorAlreadySet();
        if (graduator_ == address(0)) revert ZeroAddress();
        graduator = graduator_;
    }

    // ============ Deposit (Called by FireToken) ============

    /// @notice Deposit tokens and credit them to a user
    /// @param beneficiary User to receive the credit
    /// @param token Token address
    /// @param amount Amount to credit
    /// @dev Called by FireToken during skim. Also used for creator allocation deposits.
    ///      Tokens must already be transferred to this contract before calling.
    ///      Verifies actual balance covers the new credits to prevent phantom deposits.
    ///      WARNING: This function is vulnerable to front-running if used with separate
    ///      transfer + deposit calls. For external callers, use depositFrom() instead.
    function deposit(address beneficiary, address token, uint256 amount) external {
        if (burnExecuted[token]) revert TokenBurned();
        if (amount == 0) revert ZeroAmount();
        if (beneficiary == address(0)) revert ZeroAddress();

        // Verify tokens were transferred - balance must cover existing + new credits
        uint256 requiredBalance = totalCredits[token] + amount;
        if (IERC20(token).balanceOf(address(this)) < requiredBalance) {
            revert InsufficientDeposit();
        }

        credits[beneficiary][token] += amount;
        totalCredits[token] += amount;

        emit Deposited(beneficiary, token, amount);
    }

    /// @notice Atomically transfer tokens and credit them to a beneficiary
    /// @param beneficiary User to receive the credit
    /// @param token Token address
    /// @param amount Amount to transfer and credit
    /// @dev Uses transferFrom to atomically transfer and credit in a single call.
    ///      Caller must have approved this contract to spend their tokens.
    ///      This prevents front-running attacks that could occur with separate
    ///      transfer + deposit calls.
    function depositFrom(address beneficiary, address token, uint256 amount) external {
        if (burnExecuted[token]) revert TokenBurned();
        if (amount == 0) revert ZeroAmount();
        if (beneficiary == address(0)) revert ZeroAddress();

        // Atomically transfer tokens from caller to this contract
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        credits[beneficiary][token] += amount;
        totalCredits[token] += amount;

        emit Deposited(beneficiary, token, amount);
    }

    // ============ Gift Functions ============

    /// @notice Gift credits via EIP-712 signature (guardian only)
    /// @param permit Gift permit struct
    /// @param signature EIP-712 signature from the user
    /// @dev Allows guardian to relay gift transactions on behalf of users
    function giftWithSig(
        GiftPermit calldata permit,
        bytes calldata signature
    ) external whenNotPaused {
        // Validate deadline
        if (block.timestamp > permit.deadline) revert PermitExpired();

        // Validate nonce
        if (permit.nonce != giftNonces[permit.user]) revert InvalidNonce();

        // Build struct hash
        bytes32 structHash = keccak256(
            abi.encode(
                GIFT_PERMIT_TYPEHASH,
                permit.user,
                permit.creator,
                permit.token,
                permit.amount,
                permit.deadline,
                permit.nonce
            )
        );

        // Verify signature
        bytes32 digest = _hashTypedDataV4(structHash);
        if (!SignatureChecker.isValidSignatureNow(permit.user, digest, signature)) {
            revert InvalidSignature();
        }

        // Increment nonce
        giftNonces[permit.user]++;

        // Execute gift
        _gift(permit.user, permit.creator, permit.token, permit.amount);
    }

    /// @notice Internal gift logic
    /// @param user Credit holder giving the gift
    /// @param creator Gift recipient
    /// @param token Token address
    /// @param amount Amount to gift
    /// @dev Post-graduation gifts go entirely to liquid to prevent tokens getting stuck
    ///      when bucket.unlocked is already true from a prior withdrawal.
    ///      Only callable by guardian
    function _gift(address user, address creator, address token, uint256 amount) internal {
        if (msg.sender != registry.guardian()) revert OnlyGuardian();
        if (user == creator) revert SelfGiftNotAllowed();
        if (burnExecuted[token]) revert TokenBurned();
        if (creator == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount < registry.minGiftAmount()) revert AmountTooSmall();
        if (credits[user][token] < amount) revert InsufficientCredits();

        // Deduct from user credits
        credits[user][token] -= amount;
        totalCredits[token] -= amount;

        // Add to creator bucket
        CreatorBucket storage bucket = creatorBuckets[creator][token];

        // If already graduated, everything goes to liquid (no vesting needed).
        // This prevents tokens getting stuck when bucket.unlocked is already true.
        // Semantically: vesting incentivizes creators to stay until graduation,
        // so post-graduation gifts should be immediately liquid.
        if (graduated[token]) {
            bucket.liquid += uint128(amount);
        } else {
            // Calculate liquid/vested split (only pre-graduation)
            uint256 vestedBps = registry.fuelVestedBps();
            uint256 vestedAmount = (amount * vestedBps) / 10000;
            uint256 liquidAmount = amount - vestedAmount;

            bucket.liquid += uint128(liquidAmount);
            bucket.vested += uint128(vestedAmount);
        }

        totalInBuckets[token] += amount;

        emit Gifted(user, creator, token, amount);
    }

    // ============ Creator Withdrawal ============

    /// @notice Withdraw liquid tokens from creator bucket
    /// @param token Token to withdraw
    /// @dev On first withdrawal after graduation, unlocks vested portion.
    function withdraw(address token) external nonReentrant whenNotPaused {
        CreatorBucket storage bucket = creatorBuckets[msg.sender][token];

        // If graduated and not yet unlocked, move vested to liquid
        if (graduated[token] && !bucket.unlocked && bucket.vested > 0) {
            bucket.liquid += bucket.vested;
            emit VestedUnlocked(msg.sender, token, bucket.vested);
            bucket.vested = 0;
            bucket.unlocked = true;
        }

        uint256 liquidAmount = bucket.liquid;
        if (liquidAmount == 0) revert InsufficientLiquid();

        bucket.liquid = 0;
        totalInBuckets[token] -= liquidAmount;

        IERC20(token).safeTransfer(msg.sender, liquidAmount);

        emit Withdrawn(msg.sender, token, liquidAmount);
    }

    // ============ Graduation ============

    /// @notice Called by FireGraduator when a token graduates
    /// @param token Token that graduated
    /// @dev Starts the burn countdown for unclaimed credits
    function onGraduated(address token) external {
        if (msg.sender != graduator) revert OnlyGraduator();

        graduated[token] = true;
        burnTime[token] = block.timestamp + registry.burnCountdownDuration();

        emit TokenGraduated(token, burnTime[token]);
    }

    // ============ Burn ============

    /// @notice Execute burn of unclaimed credits after countdown
    /// @param token Token to burn unclaimed credits for
    /// @dev Burns all credits not in creator buckets. Can only be called once per token.
    function executeBurn(address token) external nonReentrant whenNotPaused {
        if (!graduated[token]) revert NotGraduated();
        if (burnTime[token] == 0 || block.timestamp < burnTime[token]) revert BurnNotReady();
        if (burnExecuted[token]) revert AlreadyBurned();

        burnExecuted[token] = true;

        // Calculate unclaimed credits (vault balance - tokens in buckets)
        uint256 vaultBalance = IERC20(token).balanceOf(address(this));
        uint256 inBuckets = totalInBuckets[token];
        uint256 unclaimed = vaultBalance > inBuckets ? vaultBalance - inBuckets : 0;

        if (unclaimed > 0) {
            // Reset total credits (they're all being burned)
            totalCredits[token] = 0;

            // Burn by transferring to zero address (or call burn if supported)
            // Note: This requires the token to not revert on transfer to address(0)
            // Alternative: Transfer to a dead address like 0x000...dEaD
            IERC20(token).safeTransfer(address(0xdead), unclaimed);

            emit CreditsBurned(token, unclaimed);
        }
    }

    // ============ View Functions ============

    /// @notice Get a user's credit balance for a token
    /// @param user User address
    /// @param token Token address
    /// @return Credit balance (0 if token has been burned)
    function getCredits(address user, address token) external view returns (uint256) {
        if (burnExecuted[token]) return 0;
        return credits[user][token];
    }

    /// @notice Get a creator's bucket for a token
    /// @param creator Creator address
    /// @param token Token address
    /// @return liquid Liquid balance
    /// @return vested Vested balance
    /// @return unlocked Whether vested has been unlocked
    function getCreatorBucket(address creator, address token)
        external
        view
        returns (uint128 liquid, uint128 vested, bool unlocked)
    {
        CreatorBucket storage bucket = creatorBuckets[creator][token];
        return (bucket.liquid, bucket.vested, bucket.unlocked);
    }

    /// @notice Get unclaimed credits for a token (amount that will be burned)
    /// @param token Token address
    /// @return Amount of unclaimed credits (0 if already burned)
    function getUnclaimedCredits(address token) external view returns (uint256) {
        if (burnExecuted[token]) return 0;
        uint256 vaultBalance = IERC20(token).balanceOf(address(this));
        uint256 inBuckets = totalInBuckets[token];
        return vaultBalance > inBuckets ? vaultBalance - inBuckets : 0;
    }

    /// @notice Check if burn countdown has elapsed
    /// @param token Token address
    /// @return True if burn can be executed
    function canBurn(address token) external view returns (bool) {
        return graduated[token] &&
               burnTime[token] != 0 &&
               block.timestamp >= burnTime[token] &&
               !burnExecuted[token];
    }

    /// @notice Get time remaining until burn
    /// @param token Token address
    /// @return Seconds remaining (0 if already elapsed or not started)
    function timeUntilBurn(address token) external view returns (uint256) {
        if (!graduated[token] || burnTime[token] == 0) {
            return type(uint256).max; // Not started
        }
        if (block.timestamp >= burnTime[token]) {
            return 0; // Elapsed
        }
        return burnTime[token] - block.timestamp;
    }

    /// @notice Get the EIP-712 domain separator
    /// @return Domain separator hash
    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    // ============ Pause Functions ============

    /// @notice Pause the vault (owner only)
    /// @dev Pauses gift, giftWithSig, withdraw, and executeBurn.
    ///      deposit and onGraduated remain functional to not break trades/graduation.
    function pause() external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        _pause();
    }

    /// @notice Unpause the vault (owner only)
    function unpause() external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        _unpause();
    }
}
