// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {V3ResponsibilityMigrationTypes} from "./V3ResponsibilityMigrationTypes.sol";

/// @notice Interface for the isolated V3 responsibility-migration prototype target.
/// @dev Existing deployed Gold V2 has no migration selector and must never be treated as this source.
interface IV3ResponsibilityMigrationTarget {
    function v3MigrationTargetBinding()
        external
        view
        returns (
            address concreteTarget,
            address expectedSource,
            uint256 expectedSourceChainId,
            address expectedToken,
            bytes32 expectedSourceCodeHash,
            bytes32 expectedSchemaHash,
            bytes32 expectedManifestHash,
            bool directNonProxyImplementation
        );

    function bindInbound(V3ResponsibilityMigrationTypes.Plan calldata plan) external;

    function cancelInbound() external;

    /// @notice Clears an expired inbound plan only when no record was imported.
    function expireUnstartedInbound() external;

    /// @dev Starts an exact-delta receipt measurement for one immutable record.
    function prepareInboundRecord(V3ResponsibilityMigrationTypes.Record calldata record) external;

    /// @dev Stages and validates the complete live-position state bound by `record.payloadHash`.
    function stageInboundPositionState(
        V3ResponsibilityMigrationTypes.Record calldata record,
        V3ResponsibilityMigrationTypes.PositionState calldata state
    ) external;

    /// @dev Stages and validates the complete settled-history state bound by `record.payloadHash`.
    function stageInboundSettledHistoryState(
        V3ResponsibilityMigrationTypes.Record calldata record,
        V3ResponsibilityMigrationTypes.SettledHistoryState calldata state
    ) external;

    /// @dev Finalizes a staged record only after the source-to-target token delta is exact.
    function finalizeInboundRecord(V3ResponsibilityMigrationTypes.Record calldata record) external;
}
