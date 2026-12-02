// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";
import {YESMiningEntryAllocation} from "./libraries/YESMiningEntryAllocation.sol";

/// @notice Delayed configuration source for the future, un-deployed YES mining Final.
/// @dev Final snapshots this value per order; this contract never holds or transfers YES.
contract YESMiningAllocationConfig is YESMiningDelayedOwnership {
    using YESMiningEntryAllocation for YESMiningEntryAllocation.Snapshot;

    uint64 public constant MIN_DELAY = 2 days;
    YESMiningEntryAllocation.Snapshot private current;
    YESMiningEntryAllocation.Snapshot private pending;
    uint64 public pendingActivatesAt;

    error NoPendingChange();
    error ChangeNotReady(uint64 activatesAt);
    error PendingChangeExists();

    event AllocationChangeScheduled(uint64 activatesAt);
    event AllocationChangeCancelled();
    event AllocationChangeActivated();

    constructor(address owner_, address pullBurnRecipient_, address multisigPayoutRecipient_) YESMiningDelayedOwnership(owner_) {
        current = YESMiningEntryAllocation.Snapshot(1_000, 1_000, 3_000, 5_000, pullBurnRecipient_, multisigPayoutRecipient_);
        current.validate();
    }

    function entryAllocation() external view returns (YESMiningEntryAllocation.Snapshot memory) { return current; }

    function _minimumDelay() internal pure virtual returns (uint64) { return MIN_DELAY; }

    function scheduleEntryAllocation(YESMiningEntryAllocation.Snapshot calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        YESMiningEntryAllocation.Snapshot memory copy = next;
        copy.validate();
        if (activatesAt < block.timestamp + _minimumDelay()) revert ChangeNotReady(activatesAt);
        pending = copy;
        pendingActivatesAt = activatesAt;
        emit AllocationChangeScheduled(activatesAt);
    }

    function cancelEntryAllocation() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending;
        pendingActivatesAt = 0;
        emit AllocationChangeCancelled();
    }

    function activateEntryAllocation() external {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        if (block.timestamp < pendingActivatesAt) revert ChangeNotReady(pendingActivatesAt);
        current = pending;
        delete pending;
        pendingActivatesAt = 0;
        emit AllocationChangeActivated();
    }
}
