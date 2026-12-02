// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";
import {YESMiningReferralAllocation} from "./libraries/YESMiningReferralAllocation.sol";

/// @notice Delayed referral-category schedule for future YESMining orders only.
contract YESMiningReferralConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;
    YESMiningReferralAllocation.Snapshot private current;
    YESMiningReferralAllocation.Snapshot private pending;
    uint64 public pendingActivatesAt;

    error NoPendingChange(); error PendingChangeExists(); error ChangeNotReady(uint64 activatesAt);
    event ReferralScheduleChangeScheduled(uint64 activatesAt); event ReferralScheduleChangeCancelled(); event ReferralScheduleChangeActivated();

    constructor(address owner_) YESMiningDelayedOwnership(owner_) { current = YESMiningReferralAllocation.Snapshot(400, 200, 400, 0); }
    function referralAllocation() external view returns (YESMiningReferralAllocation.Snapshot memory) { return current; }
    function _minimumDelay() internal pure virtual returns (uint64) { return MIN_DELAY; }
    function scheduleReferralAllocation(YESMiningReferralAllocation.Snapshot calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        YESMiningReferralAllocation.validate(next);
        if (activatesAt < block.timestamp + _minimumDelay()) revert ChangeNotReady(activatesAt);
        pending = next; pendingActivatesAt = activatesAt; emit ReferralScheduleChangeScheduled(activatesAt);
    }
    function cancelReferralAllocation() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending; pendingActivatesAt = 0; emit ReferralScheduleChangeCancelled();
    }
    function activateReferralAllocation() external {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        if (block.timestamp < pendingActivatesAt) revert ChangeNotReady(pendingActivatesAt);
        current = pending; delete pending; pendingActivatesAt = 0; emit ReferralScheduleChangeActivated();
    }
}
