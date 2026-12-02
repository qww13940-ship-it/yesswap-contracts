// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {V3ResponsibilityMigrationTypes} from "../migration/v3/V3ResponsibilityMigrationTypes.sol";

interface IV3StoreMigrationBinding {
    function migrationCoordinator() external view returns (address);
    function migrationSealed() external view returns (bool);
}

interface IV3FixedCoordinatorPlan {
    function plan() external view returns (V3ResponsibilityMigrationTypes.Plan memory);
}

/// @notice Fixed linked implementation of the two new Root asset exits.
/// @dev Solidity links this library at build time; callers cannot select implementation or target.
///      Its public functions execute in the Root's context, so token custody remains solely in the Root.
library YESMiningV35MigrationOperations {
    using SafeERC20 for IERC20;

    error AssetGuardianOnly(address caller);
    error AssetExitUnavailable();
    error MigrationInProgress(address coordinator);
    error ForeignAssetBalanceShortfall(uint256 expected, uint256 actual);
    error ExactTransferShortfall(address recipient, uint256 expected, uint256 actual);
    error ExactTransferSourceDelta(uint256 expected, uint256 actual);
    error MigrationAssetNotAuthorized(address caller);
    error MigrationAssetInvalidRecipient(address recipient);
    error MigrationAssetLiabilityShortfall(uint256 amount, uint256 available);

    event MigrationAssetExported(address indexed coordinator, address indexed recipient, uint256 amount);
    event ForeignAssetReleased(address indexed token, address indexed recipient, uint256 amount);

    /// @notice Release a paused Root's non-YES asset only through its immutable Guardian.
    function releaseForeignAsset(
        address guardian,
        address yes,
        address token,
        address recipient,
        uint256 amount,
        bool rootPaused,
        address store,
        uint256 trackedDomainCashYes,
        uint256 totalResponsibilityYes
    ) public {
        if (msg.sender != guardian) revert AssetGuardianOnly(msg.sender);
        if (token == address(0) || recipient == address(0) || amount == 0 || !rootPaused) revert AssetExitUnavailable();
        // No recovery while a coordinator has frozen the outbound responsibility set.
        address coordinator = IV3StoreMigrationBinding(store).migrationCoordinator();
        if (coordinator != address(0)) revert MigrationInProgress(coordinator);
        IERC20 asset = IERC20(token);
        uint256 beforeSource = asset.balanceOf(address(this));
        uint256 beforeRecipient = asset.balanceOf(recipient);
        if (token == yes) {
            // Domain cash already backs its obligations. Preserve both complete domain cash
            // and all responsibilities without double-counting those same backed assets.
            uint256 protectedAmount = trackedDomainCashYes > totalResponsibilityYes
                ? trackedDomainCashYes : totalResponsibilityYes;
            if (beforeSource < protectedAmount || amount > beforeSource - protectedAmount) {
                revert ForeignAssetBalanceShortfall(amount, beforeSource > protectedAmount ? beforeSource - protectedAmount : 0);
            }
        } else if (beforeSource < amount) revert ForeignAssetBalanceShortfall(amount, beforeSource);
        asset.safeTransfer(recipient, amount);
        uint256 removed = beforeSource - asset.balanceOf(address(this));
        uint256 received = asset.balanceOf(recipient) - beforeRecipient;
        if (removed != amount) revert ExactTransferSourceDelta(amount, removed);
        if (received != amount) revert ExactTransferShortfall(recipient, amount, received);
        emit ForeignAssetReleased(token, recipient, amount);
    }

    /// @notice Export exact live responsibility only via Store's fixed factory coordinator.
    /// @dev The coordinator pre-binds target runtime/schema/manifest and Target verifies exact receipt.
    function exportMigrationAsset(
        address store,
        address yes,
        address recipient,
        uint256 amount,
        bool rootPaused,
        uint256 stressLiabilityYes,
        uint256 referralLiabilityYes,
        uint256 promotionLiabilityYes
    ) public {
        IV3StoreMigrationBinding binding = IV3StoreMigrationBinding(store);
        address coordinator = binding.migrationCoordinator();
        // Store is the direct caller (Store.exportSourceAsset -> Root), not the coordinator.
        if (msg.sender != store || coordinator == address(0)) revert MigrationAssetNotAuthorized(msg.sender);
        if (!rootPaused || binding.migrationSealed() || recipient == address(0) || amount == 0) {
            revert MigrationAssetInvalidRecipient(recipient);
        }
        V3ResponsibilityMigrationTypes.Plan memory approved = IV3FixedCoordinatorPlan(coordinator).plan();
        if (approved.source != coordinator || approved.token != yes || approved.target != recipient
            || recipient.codehash != approved.targetCodeHash || approved.schemaHash == bytes32(0)
            || approved.manifestHash == bytes32(0)) revert MigrationAssetInvalidRecipient(recipient);
        IERC20 token = IERC20(yes);
        uint256 balance = token.balanceOf(address(this));
        // The fixed coordinator exports a precommitted record exactly once. Its records
        // include live responsibilities AND derived reserve surplus, so responsibility
        // is not an upper bound for each transfer of the complete migration snapshot.
        if (amount > balance) revert MigrationAssetLiabilityShortfall(amount, balance);
        uint256 beforeRecipient = token.balanceOf(recipient);
        token.safeTransfer(recipient, amount);
        uint256 removed = balance - token.balanceOf(address(this));
        uint256 received = token.balanceOf(recipient) - beforeRecipient;
        if (removed != amount) revert ExactTransferSourceDelta(amount, removed);
        if (received != amount) revert ExactTransferShortfall(recipient, amount, received);
        emit MigrationAssetExported(coordinator, recipient, amount);
    }
}
