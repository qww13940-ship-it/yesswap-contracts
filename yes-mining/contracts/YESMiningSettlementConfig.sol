// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";

/// @notice Delayed settlement settings for future YESMining orders only.
/// @dev The Final copies this snapshot into each order and this contract never holds or transfers YES.
contract YESMiningSettlementConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;
    /// @dev Lowest bit is the qualification flag; upper 64 bits are reserved and must be zero in global config.
    /// The Final writes its effective packed fee-category snapshot into the upper bits of each order copy.
    struct Snapshot { uint16 yieldFeeBps; address yieldFeeRecipient; uint72 flags; }
    Snapshot private current;
    Snapshot private pending;
    uint64 public pendingActivatesAt;

    error InvalidSettlementConfig(); error NoPendingChange(); error PendingChangeExists(); error ChangeNotReady(uint64 activatesAt);
    event SettlementChangeScheduled(uint64 activatesAt); event SettlementChangeCancelled(); event SettlementChangeActivated();

    constructor(address owner_, address defaultFeeRecipient_) YESMiningDelayedOwnership(owner_) {
        if (defaultFeeRecipient_ == address(0)) revert InvalidSettlementConfig();
        current = Snapshot(_initialYieldFeeBps(), defaultFeeRecipient_, 0);
    }

    /// @dev Shared/legacy configurations retain their 10% default. The independently deployed
    ///      formal YESMining candidate overrides this hook to begin at its governed 20% floor.
    function _initialYieldFeeBps() internal pure virtual returns (uint16) { return 1_000; }

    /// @dev Shared/legacy configurations retain the broad 0%–100% representation range.
    ///      The formal-only subclass narrows this to 20%–30% before anything can be scheduled.
    function _validateSettlementSnapshot(Snapshot memory next) internal pure virtual {
        if (next.yieldFeeBps > 10_000 || (next.yieldFeeBps != 0 && next.yieldFeeRecipient == address(0)) || (next.flags >> 1) != 0) {
            revert InvalidSettlementConfig();
        }
    }

    /// @dev Production default stays at the immutable public two-day minimum.
    ///      Explicitly named TEST_ONLY subclasses may override this internal hook only.
    function _minimumDelay() internal pure virtual returns (uint64) { return MIN_DELAY; }

    function settlement() external view returns (Snapshot memory) { return current; }

    function scheduleSettlement(Snapshot calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        _validateSettlementSnapshot(next);
        if (activatesAt < block.timestamp + _minimumDelay()) revert ChangeNotReady(activatesAt);
        pending = next; pendingActivatesAt = activatesAt; emit SettlementChangeScheduled(activatesAt);
    }

    function cancelSettlement() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending; pendingActivatesAt = 0; emit SettlementChangeCancelled();
    }

    function activateSettlement() external {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        if (block.timestamp < pendingActivatesAt) revert ChangeNotReady(pendingActivatesAt);
        current = pending; delete pending; pendingActivatesAt = 0; emit SettlementChangeActivated();
    }
}
