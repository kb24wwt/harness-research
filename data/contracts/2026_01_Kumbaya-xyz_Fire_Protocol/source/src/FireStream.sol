// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721Receiver } from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { IFireRegistry } from "./interfaces/IFireRegistry.sol";
import { INonfungiblePositionManager } from "./interfaces/IUniswapV3.sol";

/// @title FireStream
/// @author Fire Protocol
/// @notice Holds graduated NFT positions and streams LP fees to beneficiaries
/// @dev After a token graduates, its full-range NFT is minted here. Anyone can
///      call claimFees() to collect LP fees and distribute them to beneficiaries.
///
/// ## Overview
/// FireStream is the final destination for graduated token NFT positions. It:
/// 1. Receives the NFT from FireGraduator at graduation
/// 2. Stores the creator address for each token
/// 3. Reads beneficiaries from registry at claim time (allows protocol updates)
///
/// ## Fee Distribution
/// ```
/// POST-GRADUATION STREAMING:
/// └── Anyone calls claimFees(token)
///     └── Collect fees from NFT position (Uniswap V3)
///     └── Read beneficiaries from registry + creator
///     └── Distribute to beneficiaries by their shares
///         └── Each beneficiary gets: fees * bps / 10000
///         └── Creator gets remainder (if total bps < 10000)
/// ```
///
/// ## Beneficiary Resolution (at claim time)
/// 1. Read protocol recipients from registry.getStreamingRecipients()
/// 2. If totalBps < 10000, add creator with remainder
/// 3. If totalBps == 10000, creator is skipped (to support future distribution mechanisms)
///
/// ## NFT Migration
/// The registry owner can migrate NFT positions to upgraded contracts or new
/// protocols via a 7-day timelock. This removes all accounting for the position.
///
contract FireStream is ReentrancyGuard, IERC721Receiver {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    /// @notice Minimum timelock duration for NFT migrations (7 days)
    uint256 public constant MIGRATION_TIMELOCK = 7 days;

    // ============ Structs ============

    /// @notice Information about a graduated token's NFT
    /// @param nftId The NFT token ID
    /// @param token0 First token in the pool
    /// @param token1 Second token in the pool
    /// @param creator Token creator
    struct TokenInfo {
        uint256 nftId;
        address token0;
        address token1;
        address creator;
    }

    /// @notice A pending NFT migration request
    /// @param newOwner The address that will receive the NFT
    /// @param executeAfter Timestamp after which the migration can be executed
    struct PendingMigration {
        address newOwner;
        uint256 executeAfter;
    }

    // ============ Immutable State ============

    /// @notice Uniswap V3 NFT Position Manager
    INonfungiblePositionManager public immutable nftManager;

    /// @notice FireRegistry for owner checks
    IFireRegistry public immutable registry;

    // ============ Settable State (one-time) ============

    /// @notice FireGraduator contract (only caller for receiveNFT)
    address public graduator;

    // ============ State ============

    /// @notice Token info mapping: asset token => info
    mapping(address => TokenInfo) internal tokenInfo;

    /// @notice Quick lookup: nftId => asset token
    mapping(uint256 => address) public nftIdToToken;

    /// @notice Pending NFT migrations: asset token => pending migration
    mapping(address => PendingMigration) public pendingMigrations;

    // ============ Events ============

    /// @notice Emitted when an NFT is received from FireGraduator
    event NFTReceived(address indexed token, uint256 indexed nftId, address indexed creator);

    /// @notice Emitted when fees are collected and distributed
    event FeesDistributed(
        address indexed token,
        uint256 fees0,
        uint256 fees1,
        uint256 numBeneficiaries
    );

    /// @notice Emitted when a beneficiary receives their share
    event BeneficiaryPaid(
        address indexed token,
        address indexed recipient,
        uint256 amount0,
        uint256 amount1
    );

    /// @notice Emitted when an NFT migration is scheduled
    event MigrationScheduled(
        address indexed token,
        uint256 indexed nftId,
        address indexed newOwner,
        uint256 executeAfter
    );

    /// @notice Emitted when a scheduled migration is cancelled
    event MigrationCancelled(address indexed token, uint256 indexed nftId);

    /// @notice Emitted when an NFT migration is executed
    event MigrationExecuted(
        address indexed token,
        uint256 indexed nftId,
        address indexed newOwner
    );

    // ============ Errors ============

    error OnlyGraduator();
    error OnlyOwner();
    error TokenNotRegistered();
    error ZeroAddress();
    error NoPendingMigration();
    error TimelockNotElapsed();
    error MigrationAlreadyPending();
    error GraduatorAlreadySet();

    // ============ Constructor ============

    /// @notice Deploy FireStream
    /// @param nftManager_ Uniswap V3 NFT Position Manager address
    /// @param registry_ FireRegistry contract address
    constructor(
        INonfungiblePositionManager nftManager_,
        IFireRegistry registry_
    ) {
        nftManager = nftManager_;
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

    // ============ ERC721 Receiver ============

    /// @notice Handle ERC721 token receipt
    /// @dev Required to receive NFT from FireGraduator
    function onERC721Received(
        address,
        address,
        uint256,
        bytes calldata
    ) external pure override returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    // ============ NFT Registration (Called by FireGraduator) ============

    /// @notice Register a graduated NFT and its creator
    /// @param token The asset token address
    /// @param nftId The NFT token ID
    /// @param creator The token creator
    /// @dev Called by FireGraduator after minting the NFT. The NFT must already
    ///      be owned by this contract when this function is called.
    function receiveNFT(
        address token,
        uint256 nftId,
        address creator
    ) external {
        if (msg.sender != graduator) revert OnlyGraduator();
        if (creator == address(0)) revert ZeroAddress();

        // Get token info from NFT
        (
            ,
            ,
            address token0,
            address token1,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
        ) = nftManager.positions(nftId);

        // Store token info
        TokenInfo storage info = tokenInfo[token];
        info.nftId = nftId;
        info.token0 = token0;
        info.token1 = token1;
        info.creator = creator;

        // Store reverse lookup
        nftIdToToken[nftId] = token;

        emit NFTReceived(token, nftId, creator);
    }

    // ============ Fee Collection ============

    /// @notice Collect and distribute LP fees for a token
    /// @param token The asset token address
    /// @dev Anyone can call this to trigger fee distribution. Beneficiaries are
    ///      read from registry at claim time, allowing protocol updates.
    function claimFees(address token) external nonReentrant {
        TokenInfo storage info = tokenInfo[token];
        if (info.nftId == 0) revert TokenNotRegistered();

        _collectAndDistributeFees(token, info);
    }

    /// @dev Collect and distribute fees to beneficiaries
    function _collectAndDistributeFees(address token, TokenInfo storage info) internal {
        // Collect all available fees from the NFT position
        (uint256 fees0, uint256 fees1) = nftManager.collect(
            INonfungiblePositionManager.CollectParams({
                tokenId: info.nftId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            })
        );

        // Skip if no fees
        if (fees0 == 0 && fees1 == 0) {
            return;
        }

        // Get protocol recipients from registry
        IFireRegistry.StreamingRecipient[] memory recipients = registry.getStreamingRecipients();
        uint16 totalBps = registry.getStreamingRecipientsTotalBps();

        // Calculate total beneficiaries (protocol + creator if < 100%)
        uint256 numBeneficiaries = recipients.length;
        bool creatorGetsShare = totalBps < 10000;
        if (creatorGetsShare) {
            numBeneficiaries++;
        }

        emit FeesDistributed(token, fees0, fees1, numBeneficiaries);

        // Distribute to protocol recipients
        uint256 remaining0 = fees0;
        uint256 remaining1 = fees1;

        for (uint256 i = 0; i < recipients.length; i++) {
            uint256 share0;
            uint256 share1;

            // Last recipient gets remaining if no creator share (handles rounding dust)
            bool isLastRecipient = i == recipients.length - 1;
            if (isLastRecipient && !creatorGetsShare) {
                share0 = remaining0;
                share1 = remaining1;
            } else {
                share0 = (fees0 * recipients[i].bps) / 10000;
                share1 = (fees1 * recipients[i].bps) / 10000;
            }

            remaining0 -= share0;
            remaining1 -= share1;

            if (share0 > 0) {
                IERC20(info.token0).safeTransfer(recipients[i].recipient, share0);
            }
            if (share1 > 0) {
                IERC20(info.token1).safeTransfer(recipients[i].recipient, share1);
            }

            emit BeneficiaryPaid(token, recipients[i].recipient, share0, share1);
        }

        // Creator gets remainder (handles rounding dust when creator has share)
        if (creatorGetsShare) {
            if (remaining0 > 0) {
                IERC20(info.token0).safeTransfer(info.creator, remaining0);
            }
            if (remaining1 > 0) {
                IERC20(info.token1).safeTransfer(info.creator, remaining1);
            }

            emit BeneficiaryPaid(token, info.creator, remaining0, remaining1);
        }
    }

    // ============ View Functions ============

    /// @notice Get the NFT ID for a token
    /// @param token Asset token address
    /// @return NFT token ID (0 if not registered)
    function getNftId(address token) external view returns (uint256) {
        return tokenInfo[token].nftId;
    }

    /// @notice Get the pool tokens for a registered token
    /// @param token Asset token address
    /// @return token0 First pool token
    /// @return token1 Second pool token
    function getPoolTokens(address token)
        external
        view
        returns (address token0, address token1)
    {
        TokenInfo storage info = tokenInfo[token];
        return (info.token0, info.token1);
    }

    /// @notice Get the creator for a token
    /// @param token Asset token address
    /// @return Creator address
    function getCreator(address token) external view returns (address) {
        return tokenInfo[token].creator;
    }

    /// @notice Check if a token is registered
    /// @param token Asset token address
    /// @return True if registered
    function isRegistered(address token) external view returns (bool) {
        return tokenInfo[token].nftId != 0;
    }

    // ============ NFT Migration Functions ============

    /// @notice Schedule an NFT migration to a new owner
    /// @param token The asset token address whose NFT will be migrated
    /// @param newOwner The address that will receive the NFT after timelock
    /// @dev Only callable by registry owner. Starts a 7-day timelock.
    function scheduleMigration(address token, address newOwner) external {
        if (msg.sender != registry.owner()) revert OnlyOwner();
        if (newOwner == address(0)) revert ZeroAddress();

        TokenInfo storage info = tokenInfo[token];
        if (info.nftId == 0) revert TokenNotRegistered();

        PendingMigration storage pending = pendingMigrations[token];
        if (pending.executeAfter != 0) revert MigrationAlreadyPending();

        uint256 executeAfter = block.timestamp + MIGRATION_TIMELOCK;
        pending.newOwner = newOwner;
        pending.executeAfter = executeAfter;

        emit MigrationScheduled(token, info.nftId, newOwner, executeAfter);
    }

    /// @notice Cancel a pending NFT migration
    /// @param token The asset token address whose migration to cancel
    /// @dev Only callable by registry owner.
    function cancelMigration(address token) external {
        if (msg.sender != registry.owner()) revert OnlyOwner();

        TokenInfo storage info = tokenInfo[token];
        if (info.nftId == 0) revert TokenNotRegistered();

        PendingMigration storage pending = pendingMigrations[token];
        if (pending.executeAfter == 0) revert NoPendingMigration();

        uint256 nftId = info.nftId;
        delete pendingMigrations[token];

        emit MigrationCancelled(token, nftId);
    }

    /// @notice Execute a scheduled NFT migration after timelock has elapsed
    /// @param token The asset token address whose NFT to migrate
    /// @dev Anyone can call this after the timelock has elapsed. Removes all
    ///      accounting for the position and transfers the NFT to the new owner.
    function executeMigration(address token) external nonReentrant {
        TokenInfo storage info = tokenInfo[token];
        if (info.nftId == 0) revert TokenNotRegistered();

        PendingMigration storage pending = pendingMigrations[token];
        if (pending.executeAfter == 0) revert NoPendingMigration();
        if (block.timestamp < pending.executeAfter) revert TimelockNotElapsed();

        // Collect and distribute any accrued fees before migration
        _collectAndDistributeFees(token, info);

        uint256 nftId = info.nftId;
        address newOwner = pending.newOwner;

        // Clear the pending migration
        delete pendingMigrations[token];

        // Clear the reverse lookup
        delete nftIdToToken[nftId];

        // Clear all token info
        delete tokenInfo[token];

        // Transfer the NFT to the new owner
        IERC721(address(nftManager)).safeTransferFrom(address(this), newOwner, nftId);

        emit MigrationExecuted(token, nftId, newOwner);
    }
}
