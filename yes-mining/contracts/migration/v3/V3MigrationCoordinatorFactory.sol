// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {V3FinalResponsibilityMigrationCoordinator} from "./V3FinalResponsibilityMigrationCoordinator.sol";

/// @notice Stateless factory for the one audited V3 exact-record coordinator implementation.
/// @dev A State Store instantiates this fixed implementation itself; the Store never accepts
///      a user-selected code-bearing contract as an asset-export authority.
contract V3MigrationCoordinatorFactory {
    mapping(address => bool) public isStandardCoordinator;

    function create(
        address owner,
        address stateStore,
        address migrationToken,
        bytes32 schemaHash,
        bytes32 manifestHash
    ) external returns (address coordinator) {
        coordinator = address(new V3FinalResponsibilityMigrationCoordinator(
            owner, stateStore, migrationToken, schemaHash, manifestHash
        ));
        isStandardCoordinator[coordinator] = true;
    }
}
