// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningEntryAllocation} from "../../libraries/YESMiningEntryAllocation.sol";
import {YESMiningReferralAllocation} from "../../libraries/YESMiningReferralAllocation.sol";
import {YESUsdReferralPath} from "../../libraries/YESUsdReferralPath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {V3ResponsibilityMigrationTypes} from "./V3ResponsibilityMigrationTypes.sol";
import {IV3MigrationStateStore} from "./IV3MigrationStateStore.sol";
import {IV3PositionStateSource} from "./IV3PositionStateSource.sol";
import {V3FinalResponsibilityMigrationCoordinator} from "./V3FinalResponsibilityMigrationCoordinator.sol";
import {V3MigrationCoordinatorFactory} from "./V3MigrationCoordinatorFactory.sol";

/// @notice Fixed-source storage for the migration-relevant portion of each future V3 order.
/// @dev The Final owns lifecycle accounting and can be deployed only with this store's immutable source binding.
///      It is unrelated to, and cannot read or mutate, deployed Gold V2.
contract V3PositionSnapshotStore is IV3MigrationStateStore {
    error OnlySource(address caller);
    error AlreadyRecorded(uint256 positionId);
    error SnapshotMissing(uint256 positionId);
    error InvalidQualificationState(uint256 positionId, uint256 targetPlusOne, uint8 purpose);
    error OnlySourceOwner(address caller);
    error OnlyMigrationCoordinator(address caller);
    error MigrationCoordinatorAlreadySet();
    error InvalidMigrationCoordinator(address coordinator);
    error InvalidCoordinatorFactory(address factory);
    error MigrationAlreadySealed();
    error MigrationCoordinatorNotSet();
    error DomainMismatch();
    error DomainReserveInsufficient(uint8 mode, uint256 required, uint256 available);
    error InvalidDomainLiabilities(uint256 positionId);
    error CommunityBudgetUnconfirmed();

    /// @dev Runtime code hash of the stateless audited V3MigrationCoordinatorFactory.
    ///      Keep this fixed so a source owner cannot bind arbitrary export authority.
    bytes32 private constant COORDINATOR_FACTORY_CODE_HASH = 0xfc40b5ad16aea48d1d3349d4475345f7cc9e50dcc3ac60f0812e9c4efc1523a6;

    struct EntryConfigSnapshot {
        uint16 pullBurnBps;
        uint16 referralBps;
        uint16 multisigPayoutBps;
        uint16 retainedPayoutBps;
        address pullBurnRecipient;
        address multisigPayoutRecipient;
        uint16 directBps;
        uint16 indirectBps;
        uint16 seepointBps;
        uint16 peerBps;
    }

    address public immutable override source;
    V3MigrationCoordinatorFactory public immutable coordinatorFactory;
    address public override migrationCoordinator;
    bool public override migrationSealed;
    mapping(uint256 => bool) public recorded;
    mapping(uint256 => EntryConfigSnapshot) private _entryConfig;
    mapping(uint256 => YESUsdReferralPath.Path) private _referralPaths;
    mapping(uint256 => uint256) public qualifierConsumedByPlusOne;
    /// @notice 0 = unconsumed; 2 = mature-position renewal. Purpose 1 is invalid in new V3 records.
    mapping(uint256 => uint8) public qualifierConsumptionPurpose;
    mapping(address => bool) public referralRecipientRecorded;
    mapping(address => bool) public promotionRecipientRecorded;
    uint256[] private _positionIds;
    address[] private _referralRecipients;
    address[] private _promotionRecipients;

    /// @notice Accounting only: YES remains exclusively in the source Root.
    struct Domain {
        uint256 yesBalance;
        uint256 stressLiabilityYes;
        uint256 principalLiabilityYes;
        uint256 rewardLiabilityYes;
        uint256 referralLiabilityYes;
        uint256 promotionLiabilityYes;
        uint256 feePaidYes;
    }
    mapping(uint8 => Domain) public domains;
    mapping(uint256 => uint8) public positionMode;
    mapping(uint256 => uint256) private positionPrincipalLiabilityYes;
    mapping(uint256 => uint256) private positionRewardLiabilityYes;
    mapping(uint8 => mapping(address => uint256)) public domainReferralYes;
    mapping(uint8 => mapping(address => uint256)) public domainPromotionYes;
    // No fabricated production caps: all configuration and counters start at zero.
    uint256 public communityMaxUsd;
    uint256 public communityMaxOrders;
    uint256 public communityMaxUsers;
    uint256 public communityBudgetYes;
    uint256 public communityEnteredUsd;
    uint256 public communityOrders;
    uint256 public communityUsers;
    mapping(address => bool) private communityMember;

    event PositionSnapshotRecorded(uint256 indexed positionId, bytes32 indexed pathHash);
    event QualificationSnapshotRecorded(uint256 indexed qualifierPositionId, uint256 indexed targetPositionId, uint8 purpose);
    event ReferralRecipientRecorded(address indexed recipient);
    event PromotionRecipientRecorded(address indexed recipient);
    event MigrationCoordinatorBound(address indexed coordinator);
    event MigrationCoordinatorCleared(address indexed coordinator);
    event SourceMigrationSealed(address indexed coordinator);

    constructor(address source_, address coordinatorFactory_) {
        if (source_ == address(0)) revert OnlySource(address(0));
        if (coordinatorFactory_ == address(0) || coordinatorFactory_.codehash != COORDINATOR_FACTORY_CODE_HASH) {
            revert InvalidCoordinatorFactory(coordinatorFactory_);
        }
        source = source_;
        coordinatorFactory = V3MigrationCoordinatorFactory(coordinatorFactory_);
    }

    /// @dev New domain writers are storage-only and source-only. No token/callback/approval route.
    ///      The source records funding only after its exact-delta token checks have passed.
    function recordDomainFunding(uint8 mode, uint256 amount) external onlySource domainWritable {
        _assertDomain(mode);
        if (amount == 0) revert DomainMismatch();
        domains[mode].yesBalance += amount;
    }

    function recordDomainPosition(uint8 mode, uint256 id, uint256 principalYes, uint256 stressYes)
        external onlySource domainWritable
    {
        _assertDomain(mode);
        if (!recorded[id]) revert SnapshotMissing(id);
        if (positionMode[id] != 0) revert AlreadyRecorded(id);
        if (principalYes == 0 || stressYes < principalYes) revert InvalidDomainLiabilities(id);
        Domain storage d = domains[mode];
        uint256 required = d.stressLiabilityYes + d.referralLiabilityYes + d.promotionLiabilityYes + stressYes;
        if (required > d.yesBalance) revert DomainReserveInsufficient(mode, required, d.yesBalance);
        positionMode[id] = mode;
        positionPrincipalLiabilityYes[id] = principalYes;
        positionRewardLiabilityYes[id] = stressYes - principalYes;
        d.stressLiabilityYes += stressYes;
        d.principalLiabilityYes += principalYes;
        d.rewardLiabilityYes += stressYes - principalYes;
    }

    function accrueDomainCredit(uint8 mode, uint256 id, address recipient, uint256 amount, bool promotion)
        external onlySource domainWritable
    {
        _assertDomainPosition(mode, id);
        if (recipient == address(0) || amount == 0) revert DomainMismatch();
        if (promotion) {
            domainPromotionYes[mode][recipient] += amount;
            domains[mode].promotionLiabilityYes += amount;
            _recordPromotionRecipient(recipient);
        } else {
            domainReferralYes[mode][recipient] += amount;
            domains[mode].referralLiabilityYes += amount;
            _recordReferralRecipient(recipient);
        }
    }

    function consumeDomainCredit(uint8 mode, address recipient, bool promotion)
        external onlySource domainWritable returns (uint256 amount)
    {
        _assertDomain(mode);
        if (promotion) {
            amount = domainPromotionYes[mode][recipient];
            domainPromotionYes[mode][recipient] = 0;
            domains[mode].promotionLiabilityYes -= amount;
        } else {
            amount = domainReferralYes[mode][recipient];
            domainReferralYes[mode][recipient] = 0;
            domains[mode].referralLiabilityYes -= amount;
        }
    }

    /// @notice Full-close only, matching the Root's sole principal/atomic/direct settlement paths.
    /// @dev Domain identity is immutable; zeroed principal prevents double release even after settlement.
    function releaseDomainLiabilities(uint8 mode, uint256 id, uint256 releasedYes)
        external onlySource domainWritable
    {
        _assertDomainPosition(mode, id);
        uint256 principalYes = positionPrincipalLiabilityYes[id];
        uint256 rewardYes = positionRewardLiabilityYes[id];
        if (releasedYes != principalYes + rewardYes) revert InvalidDomainLiabilities(id);
        Domain storage d = domains[mode];
        d.stressLiabilityYes -= releasedYes;
        d.principalLiabilityYes -= principalYes;
        d.rewardLiabilityYes -= rewardYes;
        positionPrincipalLiabilityYes[id] = 0;
        positionRewardLiabilityYes[id] = 0;
    }

    /// @dev Root still checks all protected global/domain reserves and performs every exact transfer.
    function debitDomainBalance(uint8 mode, uint256 amount) external onlySource domainWritable {
        _assertDomain(mode);
        uint256 available = domains[mode].yesBalance;
        if (amount > available) revert DomainReserveInsufficient(mode, amount, available);
        domains[mode].yesBalance = available - amount;
    }

    function recordDomainFee(uint8 mode, uint256 id, uint256 feeYes) external onlySource domainWritable {
        _assertDomainPosition(mode, id);
        domains[mode].feePaidYes += feeYes;
    }

    function configureCommunity(uint256 usdCap, uint256 orderCap, uint256 userCap, uint256 budgetYes)
        external onlySource domainWritable
    {
        if (communityOrders != 0 || usdCap == 0 || orderCap == 0 || userCap == 0 || budgetYes == 0)
            revert CommunityBudgetUnconfirmed();
        communityMaxUsd = usdCap;
        communityMaxOrders = orderCap;
        communityMaxUsers = userCap;
        communityBudgetYes = budgetYes;
    }

    function recordCommunityEntry(address user, uint256 principalUsd) external onlySource domainWritable {
        if (user == address(0) || principalUsd == 0 || communityBudgetYes == 0
            || communityEnteredUsd + principalUsd > communityMaxUsd || communityOrders + 1 > communityMaxOrders)
            revert CommunityBudgetUnconfirmed();
        if (!communityMember[user]) {
            if (++communityUsers > communityMaxUsers) revert CommunityBudgetUnconfirmed();
            communityMember[user] = true;
        }
        communityEnteredUsd += principalUsd;
        communityOrders++;
    }

    function domainState(uint8 mode) external view returns (Domain memory) { return domains[mode]; }
    function domainBalance(uint8 mode) external view returns (uint256) { return domains[mode].yesBalance; }
    function availableDomainPayoutReserve(uint8 mode) external view returns (uint256) {
        Domain storage d = domains[mode];
        uint256 protected = d.referralLiabilityYes + d.promotionLiabilityYes;
        return d.yesBalance > protected ? d.yesBalance - protected : 0;
    }

    function _assertDomain(uint8 mode) private pure {
        if (mode != 1 && mode != 2) revert DomainMismatch();
    }

    function _assertDomainPosition(uint8 mode, uint256 id) private view {
        _assertDomain(mode);
        if (positionMode[id] != mode) revert DomainMismatch();
        if (positionPrincipalLiabilityYes[id] == 0) revert InvalidDomainLiabilities(id);
    }

    function recordPositionSnapshot(
        uint256 positionId,
        YESMiningEntryAllocation.Snapshot calldata allocation,
        YESMiningReferralAllocation.Snapshot calldata referral,
        YESUsdReferralPath.Path calldata path
    ) external onlySource {
        if (recorded[positionId]) revert AlreadyRecorded(positionId);
        recorded[positionId] = true;
        _entryConfig[positionId] = EntryConfigSnapshot({
            pullBurnBps: allocation.pullBurnBps,
            referralBps: allocation.referralBps,
            multisigPayoutBps: allocation.multisigPayoutBps,
            retainedPayoutBps: allocation.retainedPayoutBps,
            pullBurnRecipient: allocation.pullBurnRecipient,
            multisigPayoutRecipient: allocation.multisigPayoutRecipient,
            directBps: referral.directBps,
            indirectBps: referral.indirectBps,
            seepointBps: referral.seepointBps,
            peerBps: referral.peerBps
        });
        _referralPaths[positionId] = path;
        _positionIds.push(positionId);
        emit PositionSnapshotRecorded(positionId, keccak256(abi.encode(path.ancestors, path.levels, path.eligible, path.count, path.userLevel)));
    }

    function recordQualificationSnapshot(uint256 qualifierPositionId, uint256 targetPlusOne, uint8 purpose) external onlySource {
        if (!recorded[qualifierPositionId] || targetPlusOne == 0 || purpose == 0 || purpose > 2) {
            revert InvalidQualificationState(qualifierPositionId, targetPlusOne, purpose);
        }
        if (qualifierConsumedByPlusOne[qualifierPositionId] != 0 || qualifierConsumptionPurpose[qualifierPositionId] != 0) {
            revert InvalidQualificationState(qualifierPositionId, targetPlusOne, purpose);
        }
        qualifierConsumedByPlusOne[qualifierPositionId] = targetPlusOne;
        qualifierConsumptionPurpose[qualifierPositionId] = purpose;
        emit QualificationSnapshotRecorded(qualifierPositionId, targetPlusOne - 1, purpose);
    }

    function recordReferralRecipient(address recipient) external onlySource {
        _recordReferralRecipient(recipient);
    }

    function _recordReferralRecipient(address recipient) private {
        if (recipient == address(0) || referralRecipientRecorded[recipient]) return;
        referralRecipientRecorded[recipient] = true;
        _referralRecipients.push(recipient);
        emit ReferralRecipientRecorded(recipient);
    }

    function recordPromotionRecipient(address recipient) external onlySource {
        _recordPromotionRecipient(recipient);
    }

    function _recordPromotionRecipient(address recipient) private {
        if (recipient == address(0) || promotionRecipientRecorded[recipient]) return;
        promotionRecipientRecorded[recipient] = true;
        _promotionRecipients.push(recipient);
        emit PromotionRecipientRecorded(recipient);
    }

    function positionCount() external view returns (uint256) { return _positionIds.length; }
    function positionIdAt(uint256 index) external view returns (uint256) { return _positionIds[index]; }
    function referralRecipientCount() external view returns (uint256) { return _referralRecipients.length; }
    function promotionRecipientCount() external view returns (uint256) { return _promotionRecipients.length; }
    function referralRecipientAt(uint256 index) external view returns (address) { return _referralRecipients[index]; }
    function promotionRecipientAt(uint256 index) external view returns (address) { return _promotionRecipients[index]; }

    /// @notice Returns a currently outstanding referral debt from the source Final's fixed recipient index.
    function migrationReferralDebtAt(uint256 index) external view returns (address recipient, uint256 amount) {
        recipient = _referralRecipients[index];
        amount = IV3PositionStateSource(source).claimableReferralYes(recipient);
    }

    /// @notice Returns a currently outstanding promotion debt from the source Final's fixed recipient index.
    function migrationPromotionDebtAt(uint256 index) external view returns (address recipient, uint256 amount) {
        recipient = _promotionRecipients[index];
        amount = IV3PositionStateSource(source).claimablePromotionYes(recipient);
    }

    /// @notice Computes true surplus from the fixed Final's actual token balance minus every current, indexed V3 obligation.
    /// @dev A caller cannot provide an aggregate, a debt amount, or a position balance; all values are read from source-bound state.
    function migrationTrueSurplus(address token) external view returns (uint256) {
        if (token == address(0) || !IV3PositionStateSource(source).paused()) revert InvalidMigrationCoordinator(token);
        uint256 protectedAmount;
        uint256 positions = _positionIds.length;
        for (uint256 i; i < positions; ++i) {
            try this.migrationLivePositionState(_positionIds[i]) returns (V3ResponsibilityMigrationTypes.PositionState memory state) {
                protectedAmount += state.stressLiabilityYes;
            } catch {
                // A position that no longer returns a live state is settled history, which carries no token responsibility.
            }
        }
        uint256 referrals = _referralRecipients.length;
        for (uint256 i; i < referrals; ++i) protectedAmount += IV3PositionStateSource(source).claimableReferralYes(_referralRecipients[i]);
        uint256 promotions = _promotionRecipients.length;
        for (uint256 i; i < promotions; ++i) protectedAmount += IV3PositionStateSource(source).claimablePromotionYes(_promotionRecipients[i]);
        uint256 balance = IERC20(token).balanceOf(source);
        return balance > protectedAmount ? balance - protectedAmount : 0;
    }

    /// @notice Creates one standard exact-record coordinator while the Final is paused.
    /// @dev A generic owner-deployed drain contract cannot acquire the source asset-export route:
    ///      this Store only accepts the implementation created by its immutable factory.
    function createMigrationCoordinator(address migrationToken, bytes32 schemaHash, bytes32 manifestHash)
        external
        override
        onlySourceOwner
        returns (address coordinator)
    {
        if (migrationCoordinator != address(0)) revert MigrationCoordinatorAlreadySet();
        if (
            migrationToken == address(0) || migrationToken != IV3PositionStateSource(source).migrationToken()
                || schemaHash == bytes32(0) || manifestHash == bytes32(0) || !IV3PositionStateSource(source).paused()
        ) {
            revert InvalidMigrationCoordinator(migrationToken);
        }
        coordinator = coordinatorFactory.create(
            IV3PositionStateSource(source).formalOwner(), address(this), migrationToken, schemaHash, manifestHash
        );
        if (!coordinatorFactory.isStandardCoordinator(coordinator)) revert InvalidMigrationCoordinator(coordinator);
        V3FinalResponsibilityMigrationCoordinator standard = V3FinalResponsibilityMigrationCoordinator(coordinator);
        if (
            address(standard.stateStore()) != address(this) || standard.sourceFinal() != source
                || standard.migrationToken() != IV3PositionStateSource(source).migrationToken()
                || standard.schemaHash() == bytes32(0) || standard.manifestHash() == bytes32(0)
        ) revert InvalidMigrationCoordinator(coordinator);
        migrationCoordinator = coordinator;
        emit MigrationCoordinatorBound(coordinator);
    }

    /// @notice Clears a pre-open coordinator binding after its plan has been cancelled.
    /// @dev This does not move assets or alter any position snapshot. A sealed source can never be cleared.
    function cancelMigrationPreparation() external onlyMigrationCoordinator {
        if (migrationSealed) revert MigrationAlreadySealed();
        address coordinator = migrationCoordinator;
        if (coordinator == address(0)) revert MigrationCoordinatorNotSet();
        migrationCoordinator = address(0);
        emit MigrationCoordinatorCleared(coordinator);
    }

    function exportSourceAsset(address target, uint256 amount) external onlyMigrationCoordinator {
        IV3PositionStateSource(source).exportMigrationAsset(target, amount);
    }

    /// @notice Permanently prevents this fixed Final from being reactivated after its inbound target has closed exactly.
    function sealMigration() external onlyMigrationCoordinator {
        if (migrationSealed) revert MigrationAlreadySealed();
        migrationSealed = true;
        emit SourceMigrationSealed(msg.sender);
    }

    function entryConfig(uint256 positionId) external view returns (EntryConfigSnapshot memory snapshot) {
        if (!recorded[positionId]) revert SnapshotMissing(positionId);
        return _entryConfig[positionId];
    }

    function referralPath(uint256 positionId) external view returns (YESUsdReferralPath.Path memory path) {
        if (!recorded[positionId]) revert SnapshotMissing(positionId);
        return _referralPaths[positionId];
    }

    /// @notice Builds the canonical live-position migration payload directly from the fixed source Final and this store.
    /// @dev This prevents an operator from reconstructing or editing entry configuration, referral path, or qualification state off-chain.
    function migrationLivePositionState(uint256 positionId)
        external
        view
        returns (V3ResponsibilityMigrationTypes.PositionState memory state)
    {
        if (!recorded[positionId]) revert SnapshotMissing(positionId);
        IV3PositionStateSource.Position memory core = IV3PositionStateSource(source).getPosition(positionId);
        if (core.owner == address(0) || core.principalReleased || core.stressLiabilityYes == 0) revert SnapshotMissing(positionId);
        EntryConfigSnapshot memory config = _entryConfig[positionId];
        state = V3ResponsibilityMigrationTypes.PositionState({
            positionId: positionId,
            owner: core.owner,
            yesIn: core.yesIn,
            entryPriceUsd: core.entryPriceUsd,
            principalUsd: core.principalUsd,
            totalRewardUsd: core.totalRewardUsd,
            claimedRewardUsd: core.claimedRewardUsd,
            stressLiabilityYes: core.stressLiabilityYes,
            capacityReservePriceUsd: core.capacityReservePriceUsd,
            startedAt: core.startedAt,
            maturesAt: core.maturesAt,
            termDays: core.termDays,
            yieldFeeBps: core.yieldFeeBps,
            yieldFeeRecipient: core.yieldFeeRecipient,
            packedYieldFeeDistribution: core.packedYieldFeeDistribution,
            maturityRenewalRequired: core.maturityRenewalRequired,
            principalReleased: core.principalReleased,
            qualifierConsumedByPlusOne: qualifierConsumedByPlusOne[positionId],
            qualifierConsumptionPurpose: qualifierConsumptionPurpose[positionId],
            entryPullBurnBps: config.pullBurnBps,
            entryReferralBps: config.referralBps,
            entryMultisigPayoutBps: config.multisigPayoutBps,
            entryRetainedPayoutBps: config.retainedPayoutBps,
            entryPullBurnRecipient: config.pullBurnRecipient,
            entryMultisigPayoutRecipient: config.multisigPayoutRecipient,
            referralDirectBps: config.directBps,
            referralIndirectBps: config.indirectBps,
            referralSeepointBps: config.seepointBps,
            referralPeerBps: config.peerBps,
            referralPath: _asMigrationReferralPath(_referralPaths[positionId])
        });
    }

    /// @notice Builds immutable history only after the source Final itself has completely settled the position.
    function migrationSettledHistoryState(uint256 positionId)
        external
        view
        returns (V3ResponsibilityMigrationTypes.SettledHistoryState memory state)
    {
        if (!recorded[positionId]) revert SnapshotMissing(positionId);
        IV3PositionStateSource.Position memory core = IV3PositionStateSource(source).getPosition(positionId);
        if (core.owner == address(0) || !core.principalReleased || core.claimedRewardUsd != core.totalRewardUsd) revert SnapshotMissing(positionId);
        state = V3ResponsibilityMigrationTypes.SettledHistoryState({
            positionId: positionId,
            owner: core.owner,
            yesIn: core.yesIn,
            entryPriceUsd: core.entryPriceUsd,
            principalUsd: core.principalUsd,
            totalRewardUsd: core.totalRewardUsd,
            claimedRewardUsd: core.claimedRewardUsd,
            startedAt: core.startedAt,
            maturesAt: core.maturesAt,
            termDays: core.termDays,
            principalReleased: core.principalReleased,
            qualifierConsumedByPlusOne: qualifierConsumedByPlusOne[positionId],
            qualifierConsumptionPurpose: qualifierConsumptionPurpose[positionId]
        });
    }

    function _asMigrationReferralPath(YESUsdReferralPath.Path storage path)
        private
        view
        returns (V3ResponsibilityMigrationTypes.ReferralPathState memory state)
    {
        state.ancestors = path.ancestors;
        state.levels = path.levels;
        state.eligible = path.eligible;
        state.count = path.count;
        state.userLevel = path.userLevel;
    }

    // Keep original migration/snapshot authority unchanged; new domain mutations cannot survive sealing.
    modifier domainWritable() {
        if (migrationSealed) revert MigrationAlreadySealed();
        _;
    }

    modifier onlySource() {
        if (msg.sender != source) revert OnlySource(msg.sender);
        _;
    }

    modifier onlySourceOwner() {
        if (msg.sender != IV3PositionStateSource(source).formalOwner()) revert OnlySourceOwner(msg.sender);
        _;
    }

    modifier onlyMigrationCoordinator() {
        if (msg.sender != migrationCoordinator) revert OnlyMigrationCoordinator(msg.sender);
        _;
    }
}
