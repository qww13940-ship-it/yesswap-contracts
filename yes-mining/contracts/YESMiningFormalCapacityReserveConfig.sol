// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";

/// @notice Delayed V3 risk-reserve policy; it affects only capacity snapshots for future orders.
/// @dev This is deliberately separate from real-time settlement. A position always converts USD
/// principal and reward using the actual settlement price, never this reserve policy price.
contract YESMiningFormalCapacityReserveConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;

    struct Policy {
        uint256 capacityReservePriceUsd;
    }

    Policy private current;
    Policy private pending;
    uint64 public pendingActivatesAt;

    error ZeroReservePrice();
    error PendingChangeExists();
    error NoPendingChange();
    error ChangeNotReady(uint64 activatesAt);

    event CapacityReservePolicyScheduled(uint256 capacityReservePriceUsd, uint64 activatesAt);
    event CapacityReservePolicyCancelled();
    event CapacityReservePolicyActivated(uint256 capacityReservePriceUsd);

    constructor(address owner_, uint256 initialCapacityReservePriceUsd) YESMiningDelayedOwnership(owner_) {
        if (initialCapacityReservePriceUsd == 0) revert ZeroReservePrice();
        current = Policy({capacityReservePriceUsd: initialCapacityReservePriceUsd});
    }

    function policy() external view returns (Policy memory) {
        return current;
    }

    function schedulePolicy(Policy calldata next, uint64 activatesAt) external onlyOwner {
        if (next.capacityReservePriceUsd == 0) revert ZeroReservePrice();
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        if (activatesAt < block.timestamp + MIN_DELAY) revert ChangeNotReady(activatesAt);
        pending = next;
        pendingActivatesAt = activatesAt;
        emit CapacityReservePolicyScheduled(next.capacityReservePriceUsd, activatesAt);
    }

    function cancelPolicy() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending;
        pendingActivatesAt = 0;
        emit CapacityReservePolicyCancelled();
    }

    function activatePolicy() external {
        uint64 activatesAt = pendingActivatesAt;
        if (activatesAt == 0) revert NoPendingChange();
        if (block.timestamp < activatesAt) revert ChangeNotReady(activatesAt);
        current = pending;
        delete pending;
        pendingActivatesAt = 0;
        emit CapacityReservePolicyActivated(current.capacityReservePriceUsd);
    }
}
