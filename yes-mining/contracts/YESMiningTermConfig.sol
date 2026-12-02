// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";

/// @notice Delayed total-yield schedule for future YESMining orders only.
/// @dev The Final converts the selected rate into an immutable USD liability at entry.
contract YESMiningTermConfig is YESMiningDelayedOwnership {
    uint64 public constant MIN_DELAY = 2 days;
    uint16 public constant MAX_TOTAL_REWARD_BPS = 20_000;
    struct Rates { uint16 days50Bps; uint16 days100Bps; uint16 days200Bps; }
    Rates private current;
    Rates private pending;
    uint64 public pendingActivatesAt;

    error InvalidTerm(uint16 termDays); error InvalidRate(); error NoPendingChange(); error PendingChangeExists(); error ChangeNotReady(uint64 activatesAt);
    event RateChangeScheduled(uint64 activatesAt); event RateChangeCancelled(); event RateChangeActivated();

    constructor(address owner_) YESMiningDelayedOwnership(owner_) { current = Rates(3_000, 6_000, 12_000); }

    function rates() external view returns (Rates memory) { return current; }
    function totalRewardBpsForTerm(uint16 termDays) external view returns (uint16) { return _rateForTerm(current, termDays); }

    function _minimumDelay() internal pure virtual returns (uint64) { return MIN_DELAY; }

    function scheduleRates(Rates calldata next, uint64 activatesAt) external onlyOwner {
        if (pendingActivatesAt != 0) revert PendingChangeExists();
        _validate(next);
        if (activatesAt < block.timestamp + _minimumDelay()) revert ChangeNotReady(activatesAt);
        pending = next; pendingActivatesAt = activatesAt; emit RateChangeScheduled(activatesAt);
    }

    function cancelRates() external onlyOwner {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        delete pending; pendingActivatesAt = 0; emit RateChangeCancelled();
    }

    function activateRates() external {
        if (pendingActivatesAt == 0) revert NoPendingChange();
        if (block.timestamp < pendingActivatesAt) revert ChangeNotReady(pendingActivatesAt);
        current = pending; delete pending; pendingActivatesAt = 0; emit RateChangeActivated();
    }

    function _rateForTerm(Rates memory source, uint16 termDays) private pure returns (uint16) {
        if (termDays == 50) return source.days50Bps;
        if (termDays == 100) return source.days100Bps;
        if (termDays == 200) return source.days200Bps;
        revert InvalidTerm(termDays);
    }

    function _validate(Rates memory value) private pure {
        if (value.days50Bps > MAX_TOTAL_REWARD_BPS || value.days100Bps > MAX_TOTAL_REWARD_BPS || value.days200Bps > MAX_TOTAL_REWARD_BPS) revert InvalidRate();
    }
}
