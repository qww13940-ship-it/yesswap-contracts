// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {V3ResponsibilityMigrationTypes} from "./V3ResponsibilityMigrationTypes.sol";

/// @notice Fixed-source state surface consumed by the V3 exact-record export coordinator.
/// @dev Implementations are immutable-bound to one Final/Vault. They expose only canonical states and
///      a coordinator-restricted exact asset path; no generic owner call or arbitrary asset recovery exists.
interface IV3MigrationStateStore {
    function source() external view returns (address);
    function migrationCoordinator() external view returns (address);
    function migrationSealed() external view returns (bool);

    /// @notice Creates a standard exact-record coordinator through the fixed Store-owned factory.
    function createMigrationCoordinator(address migrationToken, bytes32 schemaHash, bytes32 manifestHash)
        external returns (address coordinator);
    function cancelMigrationPreparation() external;
    function sealMigration() external;

    function positionCount() external view returns (uint256);
    function positionIdAt(uint256 index) external view returns (uint256);
    function referralRecipientCount() external view returns (uint256);
    function promotionRecipientCount() external view returns (uint256);
    function migrationReferralDebtAt(uint256 index) external view returns (address recipient, uint256 amount);
    function migrationPromotionDebtAt(uint256 index) external view returns (address recipient, uint256 amount);
    function migrationTrueSurplus(address token) external view returns (uint256);

    function migrationLivePositionState(uint256 positionId)
        external view returns (V3ResponsibilityMigrationTypes.PositionState memory state);
    function migrationSettledHistoryState(uint256 positionId)
        external view returns (V3ResponsibilityMigrationTypes.SettledHistoryState memory state);

    function exportSourceAsset(address target, uint256 amount) external;
}
