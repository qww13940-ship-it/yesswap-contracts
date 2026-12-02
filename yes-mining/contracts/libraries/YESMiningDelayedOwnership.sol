// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Ownership governance for the un-deployed YESMining candidate.
/// @dev Direct ownership transfer and renounce are disabled; a new owner must accept after a cancellable two-day delay.
abstract contract YESMiningDelayedOwnership is Ownable {
    uint64 public constant OWNERSHIP_TRANSFER_DELAY = 2 days;
    address public pendingOwner;
    uint64 public pendingOwnerActivatesAt;

    error DirectOwnershipTransferDisabled();
    error OwnershipTransferAlreadyPending();
    error InvalidPendingOwner();
    error OwnershipTransferNotReady(uint64 activatesAt);
    error NotPendingOwner(address caller);
    error OwnershipTransferLocked();

    event OwnershipTransferScheduled(address indexed currentOwner, address indexed pendingOwner, uint64 activatesAt);
    event OwnershipTransferCancelled(address indexed currentOwner, address indexed pendingOwner);

    constructor(address initialOwner) Ownable(initialOwner) {}

    function transferOwnership(address) public pure override { revert DirectOwnershipTransferDisabled(); }
    function renounceOwnership() public pure override { revert DirectOwnershipTransferDisabled(); }

    function _ownershipTransferDelay() internal pure virtual returns (uint64) { return OWNERSHIP_TRANSFER_DELAY; }
    function _ownershipTransferAllowed() internal view virtual returns (bool) { return true; }

    function scheduleOwnershipTransfer(address nextOwner, uint64 activatesAt) external onlyOwner {
        if (!_ownershipTransferAllowed()) revert OwnershipTransferLocked();
        if (nextOwner == address(0) || nextOwner == owner()) revert InvalidPendingOwner();
        if (pendingOwner != address(0)) revert OwnershipTransferAlreadyPending();
        if (activatesAt < block.timestamp + _ownershipTransferDelay()) revert OwnershipTransferNotReady(activatesAt);
        pendingOwner = nextOwner;
        pendingOwnerActivatesAt = activatesAt;
        emit OwnershipTransferScheduled(owner(), nextOwner, activatesAt);
    }

    function cancelOwnershipTransfer() external onlyOwner {
        address nextOwner = pendingOwner;
        if (nextOwner == address(0)) revert InvalidPendingOwner();
        delete pendingOwner;
        delete pendingOwnerActivatesAt;
        emit OwnershipTransferCancelled(owner(), nextOwner);
    }

    function acceptScheduledOwnership() external {
        if (!_ownershipTransferAllowed()) revert OwnershipTransferLocked();
        if (msg.sender != pendingOwner) revert NotPendingOwner(msg.sender);
        uint64 activatesAt = pendingOwnerActivatesAt;
        if (block.timestamp < activatesAt) revert OwnershipTransferNotReady(activatesAt);
        delete pendingOwner;
        delete pendingOwnerActivatesAt;
        _transferOwnership(msg.sender);
    }

}
