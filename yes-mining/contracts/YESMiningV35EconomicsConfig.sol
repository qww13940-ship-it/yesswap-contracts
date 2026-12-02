// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDelayedOwnership} from "./libraries/YESMiningDelayedOwnership.sol";
import {YESMiningEntryAllocation} from "./libraries/YESMiningEntryAllocation.sol";
import {YESMiningReferralAllocation} from "./libraries/YESMiningReferralAllocation.sol";

/// @notice Owner-governed V3.5 entry and market allocation source for future order snapshots.
/// @dev This module stores ratios only. It holds no YES, moves no asset, and has no order, relation, or level state.
contract YESMiningV35EconomicsConfig is YESMiningDelayedOwnership {
    uint16 private constant BPS = 10_000;

    address private constant INITIAL_OWNER = 0xA84AA57ce872e86E8bc9D2666154D16752f67853;
    address private constant BURN_RECIPIENT = 0x000000000000000000000000000000000000dEaD;
    address private constant COMMUNITY_RECIPIENT = 0x596A872ceB89FE84dcdD7FdAe9615ED11425D34C;
    address private constant MARKET_REMAINDER_RECIPIENT = 0x170f9fc1D82761030a4648aF53D7614cA2031915;

    YESMiningEntryAllocation.Snapshot private currentEntry;
    YESMiningReferralAllocation.Snapshot private currentReferral;

    /// @dev Monotonic active-configuration version, starting at the constructor defaults.
    uint256 private currentVersion;

    error BpsExceedsMaximum(uint8 schedule, uint8 index, uint16 value);
    error InvalidEntryTotal(uint256 total);
    error MarketEntryMismatch(uint256 marketTotal, uint16 entryMarketBps);
    error FixedRecipientMismatch();

    /// @notice Emitted only after both allocation layers have passed validation and changed atomically.
    /// @dev Entry order is burn/market/community/reserve; market order is direct/indirect/differential/peer.
    event AllocationsUpdated(
        uint256 indexed previousVersion,
        uint256 indexed newVersion,
        uint16[4] oldEntry,
        uint16[4] newEntry,
        uint16[4] oldMarket,
        uint16[4] newMarket
    );

    constructor() YESMiningDelayedOwnership(INITIAL_OWNER) {
        currentEntry = YESMiningEntryAllocation.Snapshot({
            pullBurnBps: 1_000,
            referralBps: 2_200,
            multisigPayoutBps: 3_800,
            retainedPayoutBps: 3_000,
            pullBurnRecipient: BURN_RECIPIENT,
            multisigPayoutRecipient: COMMUNITY_RECIPIENT
        });
        currentReferral = YESMiningReferralAllocation.Snapshot({
            directBps: 600,
            indirectBps: 400,
            seepointBps: 1_000,
            peerBps: 200
        });
        currentVersion = 1;
    }

    /// @notice Root-compatible entry allocation snapshot for a newly created order.
    function entryAllocation() external view returns (YESMiningEntryAllocation.Snapshot memory) {
        return currentEntry;
    }

    /// @notice Root-compatible referral allocation snapshot for a newly created order.
    /// @dev `seepointBps` is the established ABI field name for V1-V10 differential BPS.
    function referralAllocation() external view returns (YESMiningReferralAllocation.Snapshot memory) {
        return currentReferral;
    }

    /// @notice Atomically reads the entry and market schedules validated by setAllocations.
    /// @dev Thin Root compatibility view; it changes neither the individual snapshot ABI nor governance state.
    function validatedSnapshot()
        external
        view
        returns (YESMiningEntryAllocation.Snapshot memory entry, YESMiningReferralAllocation.Snapshot memory market)
    {
        entry = currentEntry;
        market = currentReferral;
        if (entry.pullBurnRecipient != BURN_RECIPIENT || entry.multisigPayoutRecipient != COMMUNITY_RECIPIENT)
            revert FixedRecipientMismatch();
        if (entry.pullBurnBps > BPS) revert BpsExceedsMaximum(0, 0, entry.pullBurnBps);
        if (entry.referralBps > BPS) revert BpsExceedsMaximum(0, 1, entry.referralBps);
        if (entry.multisigPayoutBps > BPS) revert BpsExceedsMaximum(0, 2, entry.multisigPayoutBps);
        if (entry.retainedPayoutBps > BPS) revert BpsExceedsMaximum(0, 3, entry.retainedPayoutBps);
        if (market.directBps > BPS) revert BpsExceedsMaximum(1, 0, market.directBps);
        if (market.indirectBps > BPS) revert BpsExceedsMaximum(1, 1, market.indirectBps);
        if (market.seepointBps > BPS) revert BpsExceedsMaximum(1, 2, market.seepointBps);
        if (market.peerBps > BPS) revert BpsExceedsMaximum(1, 3, market.peerBps);
        uint256 entryTotal = uint256(entry.pullBurnBps) + entry.referralBps + entry.multisigPayoutBps + entry.retainedPayoutBps;
        uint256 marketTotal = uint256(market.directBps) + market.indirectBps + market.seepointBps + market.peerBps;
        if (entryTotal != BPS) revert InvalidEntryTotal(entryTotal);
        if (marketTotal != entry.referralBps) revert MarketEntryMismatch(marketTotal, entry.referralBps);
    }

    /// @notice Version of the currently active allocation pair.
    function version() external view returns (uint256) {
        return currentVersion;
    }

    /// @notice Fixed burn recipient; it cannot be changed through allocation configuration.
    function burnRecipient() external pure returns (address) {
        return BURN_RECIPIENT;
    }

    /// @notice Fixed community recipient; it cannot be changed through allocation configuration.
    function communityRecipient() external pure returns (address) {
        return COMMUNITY_RECIPIENT;
    }

    /// @notice Fixed recipient for every unallocated market portion.
    /// @dev This covers direct, indirect, differential, and peer qualification shortfalls; no qualification policy is implemented here.
    function marketRemainderRecipient() external pure returns (address) {
        return MARKET_REMAINDER_RECIPIENT;
    }

    /// @notice Atomically replace both active allocation layers for later Root order snapshots.
    /// @param entry BPS in burn/market/community/reserve order.
    /// @param market BPS in direct/indirect/differential/peer order.
    function setAllocations(uint16[4] calldata entry, uint16[4] calldata market) external onlyOwner {
        _validate(entry, market);

        uint16[4] memory oldEntry = _entryBps(currentEntry);
        uint16[4] memory oldMarket = _marketBps(currentReferral);
        uint16[4] memory newEntry = entry;
        uint16[4] memory newMarket = market;
        uint256 previousVersion = currentVersion;
        uint256 newVersion = previousVersion + 1;

        currentEntry.pullBurnBps = entry[0];
        currentEntry.referralBps = entry[1];
        currentEntry.multisigPayoutBps = entry[2];
        currentEntry.retainedPayoutBps = entry[3];

        currentReferral.directBps = market[0];
        currentReferral.indirectBps = market[1];
        currentReferral.seepointBps = market[2];
        currentReferral.peerBps = market[3];
        currentVersion = newVersion;

        emit AllocationsUpdated(previousVersion, newVersion, oldEntry, newEntry, oldMarket, newMarket);
    }

    function _validate(uint16[4] calldata entry, uint16[4] calldata market) private pure {
        uint256 entryTotal;
        uint256 marketTotal;
        for (uint8 i; i < 4; ++i) {
            if (entry[i] > BPS) revert BpsExceedsMaximum(0, i, entry[i]);
            entryTotal += entry[i];
            if (market[i] > BPS) revert BpsExceedsMaximum(1, i, market[i]);
            marketTotal += market[i];
        }
        if (entryTotal != BPS) revert InvalidEntryTotal(entryTotal);
        if (marketTotal != entry[1]) revert MarketEntryMismatch(marketTotal, entry[1]);
    }

    function _entryBps(YESMiningEntryAllocation.Snapshot memory snapshot) private pure returns (uint16[4] memory bps) {
        bps = [snapshot.pullBurnBps, snapshot.referralBps, snapshot.multisigPayoutBps, snapshot.retainedPayoutBps];
    }

    function _marketBps(YESMiningReferralAllocation.Snapshot memory snapshot) private pure returns (uint16[4] memory bps) {
        bps = [snapshot.directBps, snapshot.indirectBps, snapshot.seepointBps, snapshot.peerBps];
    }
}
