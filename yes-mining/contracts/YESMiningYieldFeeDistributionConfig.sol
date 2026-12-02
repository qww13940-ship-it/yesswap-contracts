// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";
import {YESMiningYieldFeeDistribution} from "./libraries/YESMiningYieldFeeDistribution.sol";

/// @notice Delayed, cancellable fee-category settings for future YESMining orders only.
/// @dev The settlement config remains the single delayed source for total fee rate and pull-burn recipient; this config determines only category proportions.
contract YESMiningYieldFeeDistributionConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;
    YESMiningYieldFeeDistribution.Snapshot private current;
    YESMiningYieldFeeDistribution.Snapshot private pending;
    uint64 public pendingActivatesAt;

    error NoPendingChange();
    error PendingChangeExists();
    error ChangeNotReady(uint64 activatesAt);

    event YieldFeeDistributionScheduled(uint64 activatesAt);
    event YieldFeeDistributionCancelled();
    event YieldFeeDistributionActivated();

    constructor(address owner_) YESMiningDelayedOwnership(owner_) {
        current = YESMiningYieldFeeDistribution.Snapshot(0, 0, 0, 10_000);
        YESMiningYieldFeeDistribution.validate(current);
    }

    function yieldFeeDistribution() external view returns (YESMiningYieldFeeDistribution.Snapshot memory) {
        return current;
    }

    function _minimumDelay() internal pure virtual returns (uint64) { return MIN_DELAY; }

    function scheduleYieldFeeDistribution(YESMiningYieldFeeDistribution.Snapshot calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        YESMiningYieldFeeDistribution.validate(next);
        if (activatesAt < block.timestamp + _minimumDelay()) revert ChangeNotReady(activatesAt);
        pending = next;
        pendingActivatesAt = activatesAt;
        emit YieldFeeDistributionScheduled(activatesAt);
    }

    function cancelYieldFeeDistribution() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending;
        pendingActivatesAt = 0;
        emit YieldFeeDistributionCancelled();
    }

    function activateYieldFeeDistribution() external {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        if (block.timestamp < pendingActivatesAt) revert ChangeNotReady(pendingActivatesAt);
        current = pending;
        delete pending;
        pendingActivatesAt = 0;
        emit YieldFeeDistributionActivated();
    }
}
