// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";

/// @notice Delayed formal-only policy for future YESMining orders.
/// @dev Existing orders snapshot the policy at creation; owner changes cannot rewrite an order retroactively.
contract YESMiningFormalPolicyConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;

    struct Policy {
        bool maturityRenewalRequired;
    }

    Policy private current;
    Policy private pending;
    uint64 public pendingActivatesAt;

    error NoPendingChange();
    error PendingChangeExists();
    error ChangeNotReady(uint64 activatesAt);

    event FormalPolicyScheduled(bool maturityRenewalRequired, uint64 activatesAt);
    event FormalPolicyCancelled();
    event FormalPolicyActivated(bool maturityRenewalRequired);

    constructor(address owner_) YESMiningDelayedOwnership(owner_) {
        current = Policy({maturityRenewalRequired: true});
    }

    function policy() external view returns (Policy memory) {
        return current;
    }

    function schedulePolicy(Policy calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        if (activatesAt < block.timestamp + MIN_DELAY) revert ChangeNotReady(activatesAt);
        pending = next;
        pendingActivatesAt = activatesAt;
        emit FormalPolicyScheduled(next.maturityRenewalRequired, activatesAt);
    }

    function cancelPolicy() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending;
        pendingActivatesAt = 0;
        emit FormalPolicyCancelled();
    }

    function activatePolicy() external {
        uint64 activatesAt = pendingActivatesAt;
        if (activatesAt == 0) revert NoPendingChange();
        if (block.timestamp < activatesAt) revert ChangeNotReady(activatesAt);
        current = pending;
        delete pending;
        pendingActivatesAt = 0;
        emit FormalPolicyActivated(current.maturityRenewalRequired);
    }
}
