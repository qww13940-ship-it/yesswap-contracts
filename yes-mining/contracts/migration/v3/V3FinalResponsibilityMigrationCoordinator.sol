// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {YESMiningDelayedOwnership} from "../../libraries/YESMiningDelayedOwnership.sol";
import {IV3ResponsibilityMigrationTarget} from "./IV3ResponsibilityMigrationTarget.sol";
import {IV3PositionStateSource} from "./IV3PositionStateSource.sol";
import {IV3MigrationStateStore} from "./IV3MigrationStateStore.sol";
import {V3ResponsibilityMigrationTypes} from "./V3ResponsibilityMigrationTypes.sol";

interface IV3ClosedInboundTarget {
    function inboundClosed() external view returns (bool);
}

/// @notice Source-side adapter that turns one fixed, paused future V3 state store into exact responsibility records.
/// @dev It cannot attach to Gold V2: the Store is immutable-source-bound at deployment, Gold V2 has no such Store,
///      and this coordinator has no generic call, owner transfer, or arbitrary asset withdrawal function.
contract V3FinalResponsibilityMigrationCoordinator is YESMiningDelayedOwnership, Pausable, ReentrancyGuard {
    uint64 public constant MIGRATION_DELAY = 2 days;
    uint64 public constant MAX_EXPORT_WINDOW = 7 days;

    error InvalidConfiguration();
    error SourceNotPaused();
    error StoreNotBound();
    error PlanAlreadyExists();
    error NoPlan();
    error PlanNotReady(uint64 opensAt);
    error PlanExpired(uint64 expiresAt);
    error PlanCannotBeCancelledAfterOpening(uint64 opensAt);
    error PlanCannotExpireBeforeWindow(uint64 expiresAt);
    error PlanHasExportedRecords();
    error InvalidTarget(address target);
    error TargetCodeHashMismatch(bytes32 expected, bytes32 actual);
    error TargetBindingMismatch();
    error RecordAlreadyRegistered(bytes32 key);
    error RecordNotRegistered(bytes32 key);
    error AlreadyExported(bytes32 key);
    error IncompleteSnapshot(uint8 category, uint256 index);
    error InvalidRecord();
    error TargetNotClosed(address target);

    event ResponsibilityRecorded(
        bytes32 indexed key,
        V3ResponsibilityMigrationTypes.RecordKind indexed kind,
        bytes32 indexed id,
        address recipient,
        uint256 amount,
        bytes32 payloadHash
    );
    event ExportPlanScheduled(
        address indexed target,
        bytes32 indexed targetCodeHash,
        bytes32 schemaHash,
        bytes32 manifestHash,
        uint64 opensAt,
        uint64 expiresAt,
        uint64 recordCount
    );
    event ExportPlanCancelled(address indexed target);
    event UnscheduledMigrationPreparationCancelled();
    event UnstartedExportPlanExpired(address indexed target, uint64 indexed expiresAt);
    event SourceMigrationSealed(address indexed target);
    event ResponsibilityExported(
        bytes32 indexed key,
        address indexed target,
        V3ResponsibilityMigrationTypes.RecordKind indexed kind,
        uint256 amount,
        bytes32 payloadHash
    );

    IV3MigrationStateStore public immutable stateStore;
    address public immutable sourceFinal;
    address public immutable migrationToken;
    bytes32 public immutable schemaHash;
    bytes32 public immutable manifestHash;

    V3ResponsibilityMigrationTypes.Plan private _plan;
    V3ResponsibilityMigrationTypes.Snapshot private _snapshot;
    bool public planExists;
    uint64 public nextRecordSequence;
    uint64 private _exportedRecordCount;

    mapping(bytes32 => V3ResponsibilityMigrationTypes.Record) private _records;
    mapping(bytes32 => V3ResponsibilityMigrationTypes.PositionState) private _positionStates;
    mapping(bytes32 => V3ResponsibilityMigrationTypes.SettledHistoryState) private _settledHistoryStates;
    mapping(bytes32 => bool) public recordExists;
    mapping(bytes32 => uint64) public recordSequence;
    mapping(bytes32 => bool) public exported;
    mapping(uint256 => bool) public positionIdRegistered;
    mapping(uint8 => mapping(address => bool)) private _recipientCounted;

    constructor(
        address owner_,
        address stateStore_,
        address migrationToken_,
        bytes32 schemaHash_,
        bytes32 manifestHash_
    ) YESMiningDelayedOwnership(owner_) {
        if (
            stateStore_ == address(0) || stateStore_.code.length == 0 || migrationToken_ == address(0)
                || migrationToken_.code.length == 0 || schemaHash_ == bytes32(0) || manifestHash_ == bytes32(0)
        ) revert InvalidConfiguration();
        stateStore = IV3MigrationStateStore(stateStore_);
        sourceFinal = stateStore.source();
        if (sourceFinal == address(0) || sourceFinal.code.length == 0) revert InvalidConfiguration();
        migrationToken = migrationToken_;
        schemaHash = schemaHash_;
        manifestHash = manifestHash_;
        _pause();
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    function plan() external view returns (V3ResponsibilityMigrationTypes.Plan memory) { return _plan; }

    function registeredRecord(bytes32 key) external view returns (V3ResponsibilityMigrationTypes.Record memory) {
        if (!recordExists[key]) revert RecordNotRegistered(key);
        return _records[key];
    }

    function registerPosition(uint256 positionId) external onlyOwner whenPaused nonReentrant returns (bytes32 key) {
        if (positionIdRegistered[positionId]) revert InvalidRecord();
        try stateStore.migrationLivePositionState(positionId) returns (V3ResponsibilityMigrationTypes.PositionState memory state) {
            positionIdRegistered[positionId] = true;
            key = _recordPosition(state);
        } catch {
            try stateStore.migrationSettledHistoryState(positionId) returns (V3ResponsibilityMigrationTypes.SettledHistoryState memory state) {
                positionIdRegistered[positionId] = true;
                key = _recordHistory(state);
            } catch { revert InvalidRecord(); }
        }
    }

    function registerReferralDebt(uint256 recipientIndex) external onlyOwner whenPaused nonReentrant returns (bytes32 key) {
        (address recipient, uint256 amount) = stateStore.migrationReferralDebtAt(recipientIndex);
        key = _recordDebt(V3ResponsibilityMigrationTypes.RecordKind.ReferralDebt, recipientIndex, recipient, amount);
    }

    function registerPromotionDebt(uint256 recipientIndex) external onlyOwner whenPaused nonReentrant returns (bytes32 key) {
        (address recipient, uint256 amount) = stateStore.migrationPromotionDebtAt(recipientIndex);
        key = _recordDebt(V3ResponsibilityMigrationTypes.RecordKind.PromotionDebt, recipientIndex, recipient, amount);
    }

    /// @notice Captures only the current exact true surplus after Store-derived live responsibility and debt checks.
    function registerDerivedTrueSurplus() external onlyOwner whenPaused nonReentrant returns (bytes32 key) {
        _assertSourcePausedAndBound();
        uint256 amount = stateStore.migrationTrueSurplus(migrationToken);
        if (amount == 0) revert InvalidRecord();
        bytes32 id = keccak256(abi.encode("YESMINING_V3_TRUE_SURPLUS", sourceFinal));
        key = _record(V3ResponsibilityMigrationTypes.RecordKind.TrueSurplus, id, IV3PositionStateSource(sourceFinal).formalOwner(), amount, bytes32(0));
    }

    /// @notice Binds an exact target after every source position and outstanding recipient debt has been registered.
    function scheduleExportPlan(address target, bytes32 targetCodeHash) external onlyOwner whenPaused nonReentrant {
        if (planExists) revert PlanAlreadyExists();
        _assertSourcePausedAndBound();
        _assertSnapshotComplete();
        if (target == address(0) || target.code.length == 0 || targetCodeHash == bytes32(0)) revert InvalidTarget(target);
        if (target.codehash != targetCodeHash) revert TargetCodeHashMismatch(targetCodeHash, target.codehash);

        uint64 opensAt = uint64(block.timestamp) + MIGRATION_DELAY;
        V3ResponsibilityMigrationTypes.Plan memory next = V3ResponsibilityMigrationTypes.Plan({
            source: address(this),
            sourceChainId: block.chainid,
            token: migrationToken,
            target: target,
            targetCodeHash: targetCodeHash,
            sourceCodeHash: address(this).codehash,
            schemaHash: schemaHash,
            manifestHash: manifestHash,
            opensAt: opensAt,
            expiresAt: opensAt + MAX_EXPORT_WINDOW,
            recordSequenceCeiling: nextRecordSequence,
            snapshot: _snapshot
        });
        _assertTargetBinding(next);
        IV3ResponsibilityMigrationTarget(target).bindInbound(next);
        _plan = next;
        planExists = true;
        emit ExportPlanScheduled(target, targetCodeHash, schemaHash, manifestHash, next.opensAt, next.expiresAt, next.snapshot.recordCount);
    }

    function cancelExportPlan() external onlyOwner whenPaused nonReentrant {
        if (!planExists) revert NoPlan();
        V3ResponsibilityMigrationTypes.Plan memory active = _plan;
        if (block.timestamp >= active.opensAt) revert PlanCannotBeCancelledAfterOpening(active.opensAt);
        IV3ResponsibilityMigrationTarget(active.target).cancelInbound();
        stateStore.cancelMigrationPreparation();
        delete _plan;
        planExists = false;
        emit ExportPlanCancelled(active.target);
    }

    /// @notice Releases a coordinator binding that never scheduled a target or exported a record.
    /// @dev This is the only recovery for a prepared-but-never-opened source. It cannot clear a plan
    ///      and cannot revive any migration that has committed responsibilities to a Target.
    function cancelUnscheduledMigrationPreparation() external onlyOwner whenPaused nonReentrant {
        if (planExists) revert PlanAlreadyExists();
        if (_exportedRecordCount != 0) revert PlanHasExportedRecords();
        _assertSourcePausedAndBound();
        stateStore.cancelMigrationPreparation();
        emit UnscheduledMigrationPreparationCancelled();
    }

    /// @notice Clears an expired plan only when no record ever left the source.
    /// @dev Any plan with an exported record remains permanently paused and must reach an audited
    ///      reconciliation/recovery state; it can never make the source business lifecycle active again.
    function expireUnstartedExportPlan() external onlyOwner whenPaused nonReentrant {
        if (!planExists) revert NoPlan();
        V3ResponsibilityMigrationTypes.Plan memory active = _plan;
        if (block.timestamp <= active.expiresAt) revert PlanCannotExpireBeforeWindow(active.expiresAt);
        if (_exportedRecordCount != 0) revert PlanHasExportedRecords();
        IV3ResponsibilityMigrationTarget(active.target).expireUnstartedInbound();
        stateStore.cancelMigrationPreparation();
        delete _plan;
        planExists = false;
        emit UnstartedExportPlanExpired(active.target, active.expiresAt);
    }

    /// @notice Permanently seals the source Final only after its bound target reconciles and closes the exact inbound snapshot.
    /// @dev Source Final remains paused; a sealed source cannot later be scheduled for activation again.
    function sealSourceMigration() external onlyOwner whenPaused nonReentrant {
        if (!planExists) revert NoPlan();
        V3ResponsibilityMigrationTypes.Plan memory active = _plan;
        _assertSourcePausedAndBound();
        _assertTargetBinding(active);
        if (!IV3ClosedInboundTarget(active.target).inboundClosed()) revert TargetNotClosed(active.target);
        stateStore.sealMigration();
        emit SourceMigrationSealed(active.target);
    }

    /// @notice Runs prepare -> fixed-source exact transfer -> finalize for one precommitted record.
    function exportRecord(bytes32 key) external onlyOwner whenPaused nonReentrant {
        if (!planExists) revert NoPlan();
        V3ResponsibilityMigrationTypes.Plan memory active = _plan;
        if (block.timestamp < active.opensAt) revert PlanNotReady(active.opensAt);
        if (block.timestamp > active.expiresAt) revert PlanExpired(active.expiresAt);
        _assertSourcePausedAndBound();
        _assertTargetBinding(active);
        if (!recordExists[key] || recordSequence[key] > active.recordSequenceCeiling) revert RecordNotRegistered(key);
        if (exported[key]) revert AlreadyExported(key);

        V3ResponsibilityMigrationTypes.Record memory record = _records[key];
        IV3ResponsibilityMigrationTarget target = IV3ResponsibilityMigrationTarget(active.target);
        target.prepareInboundRecord(record);
        if (record.kind == V3ResponsibilityMigrationTypes.RecordKind.PositionStressReserve) {
            target.stageInboundPositionState(record, _positionStates[key]);
        } else if (record.kind == V3ResponsibilityMigrationTypes.RecordKind.SettledHistory) {
            target.stageInboundSettledHistoryState(record, _settledHistoryStates[key]);
        }
        if (record.kind != V3ResponsibilityMigrationTypes.RecordKind.SettledHistory) {
            stateStore.exportSourceAsset(active.target, record.amount);
        }
        target.finalizeInboundRecord(record);
        exported[key] = true;
        unchecked { ++_exportedRecordCount; }
        emit ResponsibilityExported(key, active.target, record.kind, record.amount, record.payloadHash);
    }

    function _recordPosition(V3ResponsibilityMigrationTypes.PositionState memory state) private returns (bytes32 key) {
        bytes32 id = V3ResponsibilityMigrationTypes.positionRecordId(state.positionId);
        key = _record(
            V3ResponsibilityMigrationTypes.RecordKind.PositionStressReserve,
            id,
            state.owner,
            state.stressLiabilityYes,
            V3ResponsibilityMigrationTypes.positionStateHash(state)
        );
        _positionStates[key] = state;
        _snapshot.livePositionCount += 1;
        _snapshot.livePrincipalUsd += state.principalUsd;
        _snapshot.liveRewardUsd += state.totalRewardUsd - state.claimedRewardUsd;
    }

    function _recordHistory(V3ResponsibilityMigrationTypes.SettledHistoryState memory state) private returns (bytes32 key) {
        bytes32 id = V3ResponsibilityMigrationTypes.settledHistoryRecordId(state.positionId);
        key = _record(
            V3ResponsibilityMigrationTypes.RecordKind.SettledHistory,
            id,
            state.owner,
            0,
            V3ResponsibilityMigrationTypes.settledHistoryStateHash(state)
        );
        _settledHistoryStates[key] = state;
        _snapshot.settledHistoryCount += 1;
    }

    function _recordDebt(V3ResponsibilityMigrationTypes.RecordKind kind, uint256 index, address recipient, uint256 amount)
        private
        returns (bytes32 key)
    {
        if (kind != V3ResponsibilityMigrationTypes.RecordKind.ReferralDebt && kind != V3ResponsibilityMigrationTypes.RecordKind.PromotionDebt) {
            revert InvalidRecord();
        }
        bytes32 id = keccak256(abi.encode("YESMINING_V3_RECIPIENT_DEBT", kind, index, recipient));
        key = _record(kind, id, recipient, amount, bytes32(0));
    }

    function _record(
        V3ResponsibilityMigrationTypes.RecordKind kind,
        bytes32 id,
        address recipient,
        uint256 amount,
        bytes32 payloadHash
    ) private returns (bytes32 key) {
        bool payloadRequired = kind == V3ResponsibilityMigrationTypes.RecordKind.PositionStressReserve
            || kind == V3ResponsibilityMigrationTypes.RecordKind.SettledHistory;
        if (planExists || id == bytes32(0) || recipient == address(0)
            || (payloadRequired ? payloadHash == bytes32(0) : payloadHash != bytes32(0))
            || (kind != V3ResponsibilityMigrationTypes.RecordKind.SettledHistory && amount == 0)) revert InvalidRecord();
        V3ResponsibilityMigrationTypes.Record memory record = V3ResponsibilityMigrationTypes.Record({
            source: address(this), sourceChainId: block.chainid, kind: kind, id: id, recipient: recipient, amount: amount, payloadHash: payloadHash
        });
        key = V3ResponsibilityMigrationTypes.recordKey(record.source, record.sourceChainId, record.kind, record.id, record.recipient);
        if (recordExists[key]) revert RecordAlreadyRegistered(key);
        recordExists[key] = true;
        _records[key] = record;
        unchecked { ++nextRecordSequence; }
        recordSequence[key] = nextRecordSequence;
        _accumulate(kind, amount, recipient);
        emit ResponsibilityRecorded(key, kind, id, recipient, amount, payloadHash);
    }

    function _accumulate(V3ResponsibilityMigrationTypes.RecordKind kind, uint256 amount, address recipient) private {
        unchecked { ++_snapshot.recordCount; }
        if (kind == V3ResponsibilityMigrationTypes.RecordKind.PositionStressReserve) _snapshot.stressReserve += amount;
        else if (kind == V3ResponsibilityMigrationTypes.RecordKind.ReferralDebt) {
            _snapshot.referralDebt += amount;
            if (!_recipientCounted[uint8(kind)][recipient]) {
                _recipientCounted[uint8(kind)][recipient] = true;
                unchecked { ++_snapshot.referralRecipientCount; }
            }
        } else if (kind == V3ResponsibilityMigrationTypes.RecordKind.PromotionDebt) {
            _snapshot.promotionDebt += amount;
            if (!_recipientCounted[uint8(kind)][recipient]) {
                _recipientCounted[uint8(kind)][recipient] = true;
                unchecked { ++_snapshot.promotionRecipientCount; }
            }
        } else if (kind == V3ResponsibilityMigrationTypes.RecordKind.TrueSurplus) _snapshot.trueSurplus += amount;
    }

    function _assertSourcePausedAndBound() private view {
        if (!IV3PositionStateSource(sourceFinal).paused()) revert SourceNotPaused();
        if (stateStore.migrationCoordinator() != address(this)) revert StoreNotBound();
    }

    function _assertSnapshotComplete() private view {
        uint256 positions = stateStore.positionCount();
        for (uint256 i; i < positions; ++i) {
            if (!positionIdRegistered[stateStore.positionIdAt(i)]) revert IncompleteSnapshot(1, i);
        }
        uint256 referrals = stateStore.referralRecipientCount();
        for (uint256 i; i < referrals; ++i) {
            (address recipient, uint256 amount) = stateStore.migrationReferralDebtAt(i);
            if (amount == 0) continue;
            bytes32 id = keccak256(abi.encode("YESMINING_V3_RECIPIENT_DEBT", V3ResponsibilityMigrationTypes.RecordKind.ReferralDebt, i, recipient));
            bytes32 key = V3ResponsibilityMigrationTypes.recordKey(address(this), block.chainid, V3ResponsibilityMigrationTypes.RecordKind.ReferralDebt, id, recipient);
            if (!recordExists[key]) revert IncompleteSnapshot(2, i);
        }
        uint256 promotions = stateStore.promotionRecipientCount();
        for (uint256 i; i < promotions; ++i) {
            (address recipient, uint256 amount) = stateStore.migrationPromotionDebtAt(i);
            if (amount == 0) continue;
            bytes32 id = keccak256(abi.encode("YESMINING_V3_RECIPIENT_DEBT", V3ResponsibilityMigrationTypes.RecordKind.PromotionDebt, i, recipient));
            bytes32 key = V3ResponsibilityMigrationTypes.recordKey(address(this), block.chainid, V3ResponsibilityMigrationTypes.RecordKind.PromotionDebt, id, recipient);
            if (!recordExists[key]) revert IncompleteSnapshot(3, i);
        }
    }

    function _assertTargetBinding(V3ResponsibilityMigrationTypes.Plan memory active) private view {
        if (active.target.codehash != active.targetCodeHash) revert TargetCodeHashMismatch(active.targetCodeHash, active.target.codehash);
        try IV3ResponsibilityMigrationTarget(active.target).v3MigrationTargetBinding() returns (
            address concreteTarget, address expectedSource, uint256 expectedSourceChainId, address expectedToken,
            bytes32 expectedSourceCodeHash, bytes32 expectedSchemaHash, bytes32 expectedManifestHash, bool directNonProxyImplementation
        ) {
            if (!directNonProxyImplementation || concreteTarget != active.target || expectedSource != address(this)
                || expectedSourceChainId != block.chainid || expectedToken != migrationToken
                || expectedSourceCodeHash != address(this).codehash || expectedSchemaHash != schemaHash || expectedManifestHash != manifestHash) {
                revert TargetBindingMismatch();
            }
        } catch { revert TargetBindingMismatch(); }
    }
}
