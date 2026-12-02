// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Value types shared exclusively by the isolated V3 responsibility-migration prototype.
/// @dev This library is not imported by, and does not add selectors to, deployed Gold V2 or any existing Final.
library V3ResponsibilityMigrationTypes {
    enum RecordKind {
        PositionStressReserve,
        ReferralDebt,
        PromotionDebt,
        SettledHistory,
        TrueSurplus
    }

    /// @notice Full referral path as snapshotted by a future V3 position.
    /// @dev It deliberately mirrors the 20-level immutable path shape used by YESMining orders.
    struct ReferralPathState {
        address[20] ancestors;
        uint8[20] levels;
        bool[20] eligible;
        uint8 count;
        uint8 userLevel;
    }

    /// @notice Full per-position economic state required to preserve a live V3 obligation.
    /// @dev `capacityReservePriceUsd` is an entry-time risk-reserve snapshot only. Both principal
    ///      and reward settlement remain denominated in USD and convert using the real-time settlement price.
    struct PositionState {
        uint256 positionId;
        address owner;
        uint256 yesIn;
        uint256 entryPriceUsd;
        uint256 principalUsd;
        uint256 totalRewardUsd;
        uint256 claimedRewardUsd;
        uint256 stressLiabilityYes;
        uint256 capacityReservePriceUsd;
        uint64 startedAt;
        uint64 maturesAt;
        uint16 termDays;
        uint16 yieldFeeBps;
        address yieldFeeRecipient;
        uint64 packedYieldFeeDistribution;
        bool maturityRenewalRequired;
        bool principalReleased;
        /// @notice The target position id plus one which consumed this position as a qualifier; zero means unconsumed.
        uint256 qualifierConsumedByPlusOne;
        /// @notice 0 = unconsumed; 2 = mature-position renewal. Purpose 1 is invalid in new V3 records.
        uint8 qualifierConsumptionPurpose;
        uint16 entryPullBurnBps;
        uint16 entryReferralBps;
        uint16 entryMultisigPayoutBps;
        uint16 entryRetainedPayoutBps;
        address entryPullBurnRecipient;
        address entryMultisigPayoutRecipient;
        uint16 referralDirectBps;
        uint16 referralIndirectBps;
        uint16 referralSeepointBps;
        uint16 referralPeerBps;
        ReferralPathState referralPath;
    }

    /// @notice Immutable facts for a fully settled order; it can never become a live position after import.
    struct SettledHistoryState {
        uint256 positionId;
        address owner;
        uint256 yesIn;
        uint256 entryPriceUsd;
        uint256 principalUsd;
        uint256 totalRewardUsd;
        uint256 claimedRewardUsd;
        uint64 startedAt;
        uint64 maturesAt;
        uint16 termDays;
        bool principalReleased;
        uint256 qualifierConsumedByPlusOne;
        /// @notice 0 = unconsumed; 2 = mature-position renewal. Purpose 1 is invalid in new V3 records.
        uint8 qualifierConsumptionPurpose;
    }

    /// @notice Exact aggregate commitment captured by the source when an export plan is scheduled.
    struct Snapshot {
        uint64 recordCount;
        uint64 livePositionCount;
        uint64 settledHistoryCount;
        uint64 referralRecipientCount;
        uint64 promotionRecipientCount;
        uint256 stressReserve;
        uint256 referralDebt;
        uint256 promotionDebt;
        uint256 trueSurplus;
        uint256 livePrincipalUsd;
        uint256 liveRewardUsd;
    }

    /// @notice Immutable-at-open export commitment. `recordSequenceCeiling` excludes records added later.
    struct Plan {
        address source;
        uint256 sourceChainId;
        address token;
        address target;
        bytes32 targetCodeHash;
        bytes32 sourceCodeHash;
        bytes32 schemaHash;
        bytes32 manifestHash;
        uint64 opensAt;
        uint64 expiresAt;
        uint64 recordSequenceCeiling;
        Snapshot snapshot;
    }

    /// @notice A single responsibility record. The canonical key includes every identity component.
    /// @dev `payloadHash` is zero for simple debt/surplus records and commits the full state for positions/history.
    struct Record {
        address source;
        uint256 sourceChainId;
        RecordKind kind;
        bytes32 id;
        address recipient;
        uint256 amount;
        bytes32 payloadHash;
    }

    function recordKey(
        address source,
        uint256 sourceChainId,
        RecordKind kind,
        bytes32 id,
        address recipient
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(source, sourceChainId, kind, id, recipient));
    }

    function recordHash(Record calldata record) internal pure returns (bytes32) {
        return keccak256(abi.encode(record.source, record.sourceChainId, record.kind, record.id, record.recipient, record.amount, record.payloadHash));
    }

    function positionRecordId(uint256 positionId) internal pure returns (bytes32) {
        return keccak256(abi.encode("YESMINING_V3_LIVE_POSITION", positionId));
    }

    function settledHistoryRecordId(uint256 positionId) internal pure returns (bytes32) {
        return keccak256(abi.encode("YESMINING_V3_SETTLED_HISTORY", positionId));
    }

    function positionStateHash(PositionState memory state) internal pure returns (bytes32) {
        return keccak256(abi.encode(state));
    }

    function settledHistoryStateHash(SettledHistoryState memory state) internal pure returns (bytes32) {
        return keccak256(abi.encode(state));
    }
}
