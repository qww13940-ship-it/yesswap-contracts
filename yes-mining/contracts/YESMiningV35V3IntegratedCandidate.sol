// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningV34V35Math} from "./YESMiningV34V35Math.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {YESMiningAllocationConfig} from "./YESMiningAllocationConfig.sol";
import {YESMiningSettlementConfig} from "./YESMiningSettlementConfig.sol";
import {YESMiningTermConfig} from "./YESMiningTermConfig.sol";
import {YESMiningV35EconomicsConfig} from "./YESMiningV35EconomicsConfig.sol";
import {YESMiningReferralConfig} from "./YESMiningReferralConfig.sol";
import {YESMiningYieldFeeDistributionConfig} from "./YESMiningYieldFeeDistributionConfig.sol";
import {IYESMiningYieldFeeDistributionRouter} from "./interfaces/IYESMiningYieldFeeDistributionRouter.sol";
import {IYESMiningReferralVerifier} from "./interfaces/IYESMiningReferralVerifier.sol";
import {IYESMiningFormalOracle} from "./interfaces/IYESMiningFormalOracle.sol";
import {YESMiningFormalPolicyConfig} from "./YESMiningFormalPolicyConfig.sol";
import {YESMiningFormalCapacityReserveConfig} from "./YESMiningFormalCapacityReserveConfig.sol";
import {V3PositionSnapshotStore} from "./migration/v3/V3PositionSnapshotStore.sol";
import {IYESMiningV35ReadOnlyEligibility} from "./interfaces/IYESMiningV35ReadOnlyEligibility.sol";
import {YESMiningV35V3ReferralAllocation} from "./libraries/YESMiningV35V3ReferralAllocation.sol";
import {YESMiningDirectReserveRealtimeOracle} from "./YESMiningDirectReserveRealtimeOracle.sol";
import {YESUsdReferralPath} from "./libraries/YESUsdReferralPath.sol";
import {YESMiningEntryAllocation} from "./libraries/YESMiningEntryAllocation.sol";
import {YESMiningReferralAllocation} from "./libraries/YESMiningReferralAllocation.sol";
import {YESMiningReserve} from "./libraries/YESMiningReserve.sol";
import {YESMiningYieldFee} from "./libraries/YESMiningYieldFee.sol";
import {YESMiningYieldFeeDistribution} from "./libraries/YESMiningYieldFeeDistribution.sol";
import {YESMiningV35MigrationOperations} from "./libraries/YESMiningV35MigrationOperations.sol";
import {YESMiningV35ReferralEligibilityFilter} from "./libraries/YESMiningV35ReferralEligibilityFilter.sol";

interface IYESMiningV3Chain56ProductionYieldFeeRouterBinding {
    function source() external view returns (address);
}

interface IYESMiningV3Chain56ProductionAssetGuardianBinding {
    function finalContract() external view returns (address);
}

/// @notice UNDEPLOYED V3.5 development candidate; copied from the mature atomic V3 root.
/// @dev Single YES asset, direct YES/USDT reserves, per-order configurable economics, defaults paused.
///      No new relation tree or rank write authority. Dependency identities are not a claim
///      of audited production binding. D14 surplus/emergency/migration exits stay disabled.
contract YESMiningV35V3Core is Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 private constant WAD = 1e18;
    uint256 private constant BPS = 10_000;
    uint16 private constant MIN_YIELD_FEE_BPS = 3_000;
    uint16 private constant MAX_YIELD_FEE_BPS = 3_000;
    address public constant YES = 0xc22955b28e092060BC5D1E1F3b9d4dcd81091111;
    address public constant PREDETERMINED_OWNER = 0xA84AA57ce872e86E8bc9D2666154D16752f67853;
    address internal constant PULL_BURN_RECIPIENT = 0x000000000000000000000000000000000000dEaD;
    address internal constant COMMUNITY_PAYOUT_RECIPIENT = 0x596A872ceB89FE84dcdD7FdAe9615ED11425D34C;
    uint256 private constant MIN_ORDER_USD = 100e18;
    uint256 private constant MAX_ORDER_USD = 500e18;
    uint256 public constant CHAIN56 = 56;
    uint64 public constant MIN_ACTIVATION_DELAY_SECONDS = 0;
    bytes32 private constant ECONOMICS_CONFIG_CODE_HASH = 0x9d8d82c613b7c124a80c4246699c69f9c4679a651d4b739c1951d95152dbf335;

    struct Position {
        address owner;
        uint256 yesIn;
        uint256 entryPriceUsd;
        uint256 principalUsd;
        uint256 totalRewardUsd;
        uint256 claimedRewardUsd;
        uint256 stressLiabilityYes;
        /// @notice Entry-time capacity snapshot; never used to alter real-time settlement.
        uint256 capacityReservePriceUsd;
        uint64 startedAt;
        uint64 maturesAt;
        uint16 termDays;
        uint16 yieldFeeBps;
        address yieldFeeRecipient;
        uint64 packedYieldFeeDistribution;
        bool maturityRenewalRequired;
        bool principalReleased;
    }

    struct AccountingState {
        uint256 stressLiabilityYes;
        uint256 referralLiabilityYes;
        uint256 livePrincipalUsd;
        uint256 liveRewardUsd;
    }

    /// @dev Keeps one entry's immutable economics in memory so the entry state machine does not rely
    ///      on a large set of independently live stack variables.

    IERC20 private immutable yesToken;
    IYESMiningFormalOracle private immutable formalOracle;
    IYESMiningReferralVerifier private immutable referralVerifier;
    YESMiningV35EconomicsConfig public immutable allocationConfig;
    YESMiningSettlementConfig private immutable settlementConfig;
    YESMiningTermConfig private immutable termConfig;
    YESMiningV35EconomicsConfig public immutable referralConfig;
    YESMiningYieldFeeDistributionConfig private immutable yieldFeeDistributionConfig;
    IYESMiningYieldFeeDistributionRouter private immutable yieldFeeDistributionRouter;
    YESMiningFormalPolicyConfig private immutable formalPolicyConfig;
    IYESMiningV35ReadOnlyEligibility private immutable communityEligibility;
    YESMiningFormalCapacityReserveConfig private immutable capacityReserveConfig;
    V3PositionSnapshotStore private immutable positionSnapshotStore;
    bytes32 private immutable yesTokenCodeHash;
    bytes32 private immutable formalOracleCodeHash;
    bytes32 private immutable formalPolicyCodeHash;
    bytes32 private immutable capacityReserveConfigCodeHash;
    bytes32 private immutable positionSnapshotStoreCodeHash;
    bytes32 private immutable communityEligibilityCodeHash;
    address private immutable formalOwnerAddress;
    address private immutable assetGuardian;

    YESMiningV34V35Math public immutable mathematics;
    bytes32 private constant MATH_CODE_HASH = 0xc51c19cf25fa48dc20dfc7aaf4d31a433097770afed26b5c4d90df55b2d41a91;
    /// @notice 0 Closed, 1 V34 community, 2 V35 formal. Formal is irreversible for new entry.
    uint8 public entryMode;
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
    /// @notice Number of a member's YES orders in this Root whose principal remains unclaimed.
    /// @dev This is accounting only; matured unclaimed orders do NOT grant new referral rewards.
    mapping(address => uint256) public unreleasedPrincipalOrderCount;
    /// @dev Principal can only be released after maturity. Thus no released order can have a future
    /// maturity, and the maximum maturity is an O(1) test for any still-live order in this Root.
    mapping(address => uint64) public latestReferralMaturesAt;
    mapping(uint8 => mapping(address => uint256)) public domainReferralYes;
    mapping(uint8 => mapping(address => uint256)) public domainPromotionYes;
    uint256 public communityMaxUsd;
    uint256 public communityMaxOrders;
    uint256 public communityMaxUsers;
    uint256 public communityBudgetYes;
    uint256 public communityEnteredUsd;
    uint256 public communityOrders;
    uint256 public communityUsers;
    mapping(address => bool) private communityMember;
    error DomainClosed();
    error DomainMismatch();
    error DomainReserveInsufficient(uint8 mode, uint256 required, uint256 available);
    error CommunityBudgetUnconfirmed();
    error InvalidMathematics();
    event DomainOpened(uint8 indexed mode);
    event DomainFunded(uint8 indexed mode, uint256 amount);
    /// @notice Exclusive next id; Store positionIdAt provides canonical complete migration enumeration.
    uint256 public nextPositionId;
    AccountingState private accounting;

    mapping(uint256 => Position) private positions;
    mapping(address => uint256) public claimableReferralYes;
    /// @notice All unallocated market portions accrue to the fixed 0x170f treasury for later claiming.
    /// @dev Direct, indirect and level-difference recipients remain in claimableReferralYes.
    mapping(address => uint256) public claimablePromotionYes;
    uint256 public promotionLiabilityYes;
    address private promotionTreasury;

    error UnsupportedChain(uint256 chainId);
    error InvalidMainnetYes2(address token, bytes32 codeHash);
    error ZeroAddress();
    error ZeroAmount();
    error OrderCapExceeded(uint256 usdValue);
    error FeeOnTransferUnsupported();
    error OutboundTransferShortfall(address recipient, uint256 expected, uint256 received);
    error OutboundTransferSourceDelta(uint256 expected, uint256 removed);
    error InvalidSettlementSnapshot();
    error InsufficientReserve(uint256 required, uint256 available);
    error ReferralPoolMismatch(uint16 configuredBps);
    error NothingToClaim();
    error PositionNotFound(uint256 id);
    error NotPositionOwner(uint256 id);
    error NotMatured(uint256 id, uint64 maturesAt);
    error InvalidTerm(uint16 termDays);
    error PrincipalAlreadyReleased(uint256 id);
    error SettlementTooSmall();
    error YesTokenCodeHashMismatch(bytes32 expected, bytes32 actual);
    error FormalOracleRequired();
    error FormalOracleCodeHashMismatch(bytes32 expected, bytes32 actual);
    error FormalPolicyCodeHashMismatch(bytes32 expected, bytes32 actual);
    error CommunityEligibilityCodeHashMismatch(bytes32 expected, bytes32 actual);
    error CommunityEligibilityFinalMismatch(address expected, address actual);
    error DirectPrincipalReleaseDisabled();
    error RenewalNotRequired(uint256 positionId);
    error QualifyingPositionNotNewer(uint256 positionId, uint256 qualifyingPositionId);
    error QualifyingPositionAlreadyConsumed(uint256 qualifyingPositionId, uint256 consumedByPositionId);
    error QualifyingPrincipalTooSmall(uint256 requiredUsd, uint256 actualUsd);
    error QualificationNotMet();
    error Unauthorized();
    error RealtimeSettlementPriceUnavailable();
    error CapacityReserveConfigCodeHashMismatch(bytes32 expected, bytes32 actual);
    error AssetGuardianOnly(address caller);
    error InvalidRecoveryToken();
    error PostDeployDependenciesInvalid();
    error PositionSnapshotStoreOnly(address caller);
    error MigrationSourceSealed();
    error MigrationInProgress(address coordinator);
    error D14AssetExitUnimplemented();
    error FixedEconomicsMismatch();
    error InvalidRenewalBasis(uint256 expected, uint256 supplied);
    error ReferralOrderCountInvariant(uint256 positionId, address owner);
    // Keep the pre-existing Root ABI error declaration after validation moved to the canonical Config.
    error InvalidReferralSchedule();
    error DirectReserveIdentityMismatch();
    error NonceAlreadyConsumed(address user, bytes32 nonce);
    mapping(address => mapping(bytes32 => bool)) public consumedNonces;

    event AtomicRenewalSnapshot(uint256 indexed oldPositionId, uint256 indexed newPositionId, address indexed user,
        uint256 principalUsd, uint256 internalPrincipalYes, uint256 netYieldYes,
        uint256 feeYes, uint256 directReservePriceUsd, uint256 allocatedOrRemovedYes);
    event EntryFundingSnapshot(uint256 indexed id, bool internalRollover, uint256 externalYesIn,
        uint256 feeBasisYes, uint256 retainedYes, uint256 allocatedOrRemovedYes, uint256 sourceBalanceAfter);


    event MiningOrderCreated(uint256 indexed id, address indexed user, uint256 yesIn, uint256 principalUsd, uint16 termDays, uint256 stressLiabilityYes);
    event QualificationConsumed(uint256 indexed qualifyingPositionId, uint256 indexed targetPositionId, uint8 indexed purpose, uint256 requiredPrincipalUsd, uint256 actualPrincipalUsd);
    event ReferralAccrued(uint256 indexed id, address indexed recipient, uint256 amount, uint8 category);
    event ReferralClaimed(address indexed recipient, uint256 amount);
    event PullBurnPaid(uint256 indexed id, address indexed recipient, uint256 amount);
    event MultisigPayoutPaid(uint256 indexed id, address indexed recipient, uint256 amount);
    event YieldFeeCharged(uint256 indexed id, uint256 feeUsd, uint256 feeYes);
    event MaturePositionReleased(uint256 indexed positionId, uint256 indexed qualifyingPositionId, address indexed user, uint256 principalUsd, uint256 grossRemainingRewardUsd, uint256 feeUsd, uint256 yesOut, uint256 settlementPriceUsd, bool renewalRequired);
    event MaturityYieldRetained(uint256 indexed positionId, address indexed user, uint256 principalUsd, uint256 retainedRewardUsd, uint256 principalYesOut, uint256 settlementPriceUsd);
    event Activated();
    event MarketingPromotionAccrued(uint256 indexed id, address indexed treasury, uint256 amount);
    event MarketingPromotionClaimed(address indexed treasury, uint256 amount);
    event ReferralQualifyingOrderOpened(uint256 indexed positionId, address indexed owner, uint256 unreleasedOrderCount);
    event ReferralQualifyingOrderReleased(uint256 indexed positionId, address indexed owner, uint256 unreleasedOrderCount);

    struct ConstructorInput {
        address mathematics_;
        address yes_;
        address formalOracle_;
        address verifier_;
        address allocationConfig_;
        address settlementConfig_;
        address termConfig_;
        address referralConfig_;
        address yieldFeeDistributionConfig_;
        address formalPolicyConfig_;
        address communityEligibility_;
        address capacityReserveConfig_;
        address positionSnapshotStore_;
        address owner_;
        address yieldFeeDistributionRouter_;
        address assetGuardian_;
        bytes32 yesTokenCodeHash_;
        bytes32 formalOracleCodeHash_;
        bytes32 formalPolicyCodeHash_;
        bytes32 capacityReserveConfigCodeHash_;
        bytes32 positionSnapshotStoreCodeHash_;
    }

    constructor(ConstructorInput memory init) {
        // Chain56-only, immutable V3 Final. The formal Oracle must be a separately
        // audited guarded realtime artifact fixed by constructor code hash.
        if (block.chainid != CHAIN56) revert UnsupportedChain(block.chainid);
        if (init.yes_ != YES || init.owner_ != PREDETERMINED_OWNER || init.allocationConfig_ == address(0)
            || init.allocationConfig_ != init.referralConfig_ || init.allocationConfig_.codehash != ECONOMICS_CONFIG_CODE_HASH)
            revert FixedEconomicsMismatch();
        if (
            init.yes_ == address(0) || init.formalOracle_ == address(0) || init.verifier_ == address(0)
                || init.settlementConfig_ == address(0) || init.termConfig_ == address(0)
                || init.referralConfig_ == address(0) || init.yieldFeeDistributionConfig_ == address(0)
                || init.formalPolicyConfig_ == address(0) || init.communityEligibility_ == address(0) || init.capacityReserveConfig_ == address(0) || init.positionSnapshotStore_ == address(0) || init.owner_ == address(0)
                || init.yieldFeeDistributionRouter_ == address(0) || init.assetGuardian_ == address(0)
                || init.capacityReserveConfigCodeHash_ == bytes32(0) || init.positionSnapshotStoreCodeHash_ == bytes32(0)
        ) revert ZeroAddress();
        if (init.mathematics_.codehash != MATH_CODE_HASH) revert InvalidMathematics();
        mathematics = YESMiningV34V35Math(init.mathematics_);
        yesToken = IERC20(init.yes_);
        formalOracle = IYESMiningFormalOracle(init.formalOracle_);
        referralVerifier = IYESMiningReferralVerifier(init.verifier_);
        allocationConfig = YESMiningV35EconomicsConfig(init.allocationConfig_);
        settlementConfig = YESMiningSettlementConfig(init.settlementConfig_);
        termConfig = YESMiningTermConfig(init.termConfig_);
        referralConfig = YESMiningV35EconomicsConfig(init.referralConfig_);
        yieldFeeDistributionConfig = YESMiningYieldFeeDistributionConfig(init.yieldFeeDistributionConfig_);
        formalPolicyConfig = YESMiningFormalPolicyConfig(init.formalPolicyConfig_);
        communityEligibility = IYESMiningV35ReadOnlyEligibility(init.communityEligibility_);
        capacityReserveConfig = YESMiningFormalCapacityReserveConfig(init.capacityReserveConfig_);
        positionSnapshotStore = V3PositionSnapshotStore(init.positionSnapshotStore_);
        yieldFeeDistributionRouter = IYESMiningYieldFeeDistributionRouter(init.yieldFeeDistributionRouter_);
        yesTokenCodeHash = init.yesTokenCodeHash_;
        formalOracleCodeHash = init.formalOracleCodeHash_;
        formalPolicyCodeHash = init.formalPolicyCodeHash_;
        capacityReserveConfigCodeHash = init.capacityReserveConfigCodeHash_;
        positionSnapshotStoreCodeHash = init.positionSnapshotStoreCodeHash_;
        communityEligibilityCodeHash = init.communityEligibility_.codehash;
        formalOwnerAddress = init.owner_;
        promotionTreasury = 0x170f9fc1D82761030a4648aF53D7614cA2031915;
        assetGuardian = init.assetGuardian_;
        _assertYesToken();
        _assertFormalOracle();
        _assertFormalPolicy();
        _assertCapacityReserveConfig();
        _assertPositionSnapshotStore();
        // The controller can bind only after this contract has an address. activateDevelopmentCandidate and
        // every order creation require that post-deployment binding before any funds can move.
        if (communityEligibilityCodeHash == bytes32(0)) revert CommunityEligibilityCodeHashMismatch(bytes32(0), bytes32(0));
        _pause();
    }

    function getPosition(uint256 id) external view returns (Position memory) { return positions[id]; }
    function accountingState() external view returns (AccountingState memory) { return accounting; }
    /// @notice Guardian-only governance read; exposes no authority or transfer path.
    function formalOwner() external view returns (address) { return formalOwnerAddress; }
    function migrationToken() external view returns (address) { return address(yesToken); }
    /// @notice Owner-proposed budgets are explicit, never fabricated constructor defaults.
    function configureCommunity(uint256 usdCap, uint256 orderCap, uint256 userCap, uint256 budgetYes)
        external onlyFormalOwner whenPaused {
        if (entryMode != 0 || communityOrders != 0 || usdCap == 0 || orderCap == 0 || userCap == 0 || budgetYes == 0)
            revert CommunityBudgetUnconfirmed();
        communityMaxUsd = usdCap; communityMaxOrders = orderCap; communityMaxUsers = userCap; communityBudgetYes = budgetYes;
    }
    /// @notice Actual exact-delta domain funding; unsolicited YES has no domain spending authority.
    function fundDomain(uint8 mode, uint256 amount) external onlyFormalOwner nonReentrant {
        if ((mode != 1 && mode != 2) || amount == 0) revert DomainMismatch();
        address coordinator = positionSnapshotStore.migrationCoordinator();
        if (coordinator != address(0)) revert MigrationInProgress(coordinator);
        _assertYesToken();
        uint256 beforeRoot = yesToken.balanceOf(address(this));
        uint256 beforeOwner = yesToken.balanceOf(msg.sender);
        yesToken.safeTransferFrom(msg.sender, address(this), amount);
        if (yesToken.balanceOf(address(this)) - beforeRoot != amount || beforeOwner - yesToken.balanceOf(msg.sender) != amount)
            revert FeeOnTransferUnsupported();
        domains[mode].yesBalance += amount;
        emit DomainFunded(mode, amount);
    }
    function openCommunity() external onlyFormalOwner whenNotPaused {
        if (entryMode != 0 || communityBudgetYes == 0 || domains[1].yesBalance < communityBudgetYes)
            revert CommunityBudgetUnconfirmed();
        entryMode = 1; emit DomainOpened(1);
    }
    function openFormal() external onlyFormalOwner whenNotPaused {
        if (entryMode == 2 || domains[2].yesBalance == 0) revert DomainClosed();
        entryMode = 2; emit DomainOpened(2);
    }
    function _availablePayoutReserve(uint8 mode) private view returns (uint256) {
        Domain storage d = domains[mode];
        uint256 protected = d.referralLiabilityYes + d.promotionLiabilityYes;
        return d.yesBalance > protected ? d.yesBalance - protected : 0;
    }

    /// @notice Delayed Guardian may recover foreign tokens or YES above all protected assets.
    /// @dev Fixed linked code preserves complete domain cash and every live responsibility.
    function releaseAssetFromGuardian(address token, address recipient, uint256 amount) external {
        YESMiningV35MigrationOperations.releaseForeignAsset(
            assetGuardian, address(yesToken), token, recipient, amount, paused(), address(positionSnapshotStore),
            domains[1].yesBalance + domains[2].yesBalance,
            accounting.stressLiabilityYes + accounting.referralLiabilityYes + promotionLiabilityYes
        );
    }

    /// @notice Sole live-YES exit is Store -> fixed Factory coordinator -> runtime-bound Target.
    function exportMigrationAsset(address recipient, uint256 amount) external {
        YESMiningV35MigrationOperations.exportMigrationAsset(
            address(positionSnapshotStore), address(yesToken), recipient, amount, paused(),
            accounting.stressLiabilityYes, accounting.referralLiabilityYes, promotionLiabilityYes
        );
    }

    /// @notice Immediately activates this separate V3.5 development candidate after binding.
    /// @dev No scheduling or time delay path exists on this candidate. This never exists on the already deployed delayed Final.
    function activateDevelopmentCandidate() external onlyFormalOwner whenPaused {
        if (positionSnapshotStore.migrationSealed()) revert MigrationSourceSealed();
        address coordinator = positionSnapshotStore.migrationCoordinator();
        if (coordinator != address(0)) revert MigrationInProgress(coordinator);
        _assertYesToken();
        _assertFormalOracle();
        _assertFormalPolicy();
        _assertCapacityReserveConfig();
        _assertPositionSnapshotStore();
        _assertCommunityEligibility();
        _assertPostDeployDependencies();
        _unpause();
        emit Activated();
    }

    /// @notice Immediate emergency stop; unpausing can only use activateDevelopmentCandidate after eligibility remains bound.
    function pause() external onlyFormalOwner whenNotPaused {
        _pause();
    }

    function mine(
        uint256 yesIn,
        uint16 termDays,
        YESUsdReferralPath.Path calldata path,
        uint64 deadline,
        bytes32 nonce,
        bytes calldata proof
    ) external nonReentrant whenNotPaused returns (uint256 id) {
        return _createOrder(yesIn, termDays, path, deadline, nonce, proof);
    }

    function renewAndReleaseMaturePosition(
        uint256 positionId,
        uint256 yesIn,
        uint16 termDays,
        YESUsdReferralPath.Path calldata path,
        uint64 deadline,
        bytes32 nonce,
        bytes calldata proof
    ) external nonReentrant whenNotPaused returns (uint256 yesOut) {
        Position storage target = _owned(positionId);
        if (!target.maturityRenewalRequired) revert RenewalNotRequired(positionId);
        if (positionMode[positionId] != entryMode || entryMode == 0) revert DomainMismatch();
        _assertMature(positionId, target);
        uint256 principalUsd = target.principalUsd;
        uint256 price = _settlementPrice(target);
        // Internal rollover basis is the OLD USD principal at CURRENT direct reserve price.
        // It is never the old historical yesIn and never fresh external transferFrom funding.
        uint256 principalYes = (principalUsd * WAD + price - 1) / price;
        if (yesIn != principalYes) revert InvalidRenewalBasis(principalYes, yesIn);
        uint256 beforeBalance = yesToken.balanceOf(address(this));
        uint256 rewardUsd = target.totalRewardUsd - target.claimedRewardUsd;
        uint256 feeYes = (rewardUsd * target.yieldFeeBps / BPS) * WAD / price;
        // Close old principal/yield FIRST, pay NET yield to wallet, keep principal inside.
        yesOut = _settleFull(positionId, target, price);
        if (beforeBalance - yesToken.balanceOf(address(this)) != yesOut + feeYes) revert FeeOnTransferUnsupported();
        (uint256 qualifyingPositionId, uint256 allocatedOrRemovedYes) = _createOrderAtPrice(principalYes, termDays, path, deadline, nonce, proof,
            msg.sig == this.renewAndReleaseMaturePosition.selector, principalUsd, price);
        _consumeMatureRenewalQualifier(positionId, qualifyingPositionId, principalUsd, target.maturesAt);
        emit AtomicRenewalSnapshot(positionId, qualifyingPositionId, msg.sender, principalUsd,
            principalYes, yesOut, feeYes, price, allocatedOrRemovedYes);
    }

    function releaseMaturePrincipalOnly(uint256 positionId)
        external nonReentrant whenNotPaused returns (uint256 yesOut)
    {
        Position storage target = _owned(positionId);
        if (!target.maturityRenewalRequired) revert RenewalNotRequired(positionId);
        _consumePrincipal(positionId, target);
        uint256 retainedRewardUsd = target.totalRewardUsd - target.claimedRewardUsd;
        accounting.livePrincipalUsd -= target.principalUsd;
        accounting.liveRewardUsd -= retainedRewardUsd;
        uint256 price = _settlementPrice(target);
        // _payoutUsd must reserve enough liquidity for the principal transfer at the live price.
        // Only after that exact transfer may the deliberately retained yield cease to be a liability.
        // The owner simultaneously forfeits the remaining reward, so its pressure reserve is
        // released in this same non-reentrant call after the exact principal transfer.
        yesOut = _payoutUsd(positionId, target, target.principalUsd, price, 0, target.principalUsd + retainedRewardUsd);
        target.claimedRewardUsd = target.totalRewardUsd;
        // The owner explicitly retained/forfeited the remaining yield, so no live payout debt survives.
        _releaseStress(positionId, target, target.principalUsd + retainedRewardUsd);
        emit MaturityYieldRetained(positionId, msg.sender, target.principalUsd, retainedRewardUsd, yesOut, price);
    }

    /// @notice Settles principal plus net yield only for orders that snapshotted renewal-disabled at entry.
    function releaseMaturePositionWhenRenewalDisabled(uint256 positionId)
        external nonReentrant whenNotPaused returns (uint256 yesOut)
    {
        Position storage target = _owned(positionId);
        if (target.maturityRenewalRequired && positionMode[positionId] != 1) revert DirectPrincipalReleaseDisabled();
        yesOut = _settleFull(positionId, target, _settlementPrice(target));
    }

    function claimReferral() external nonReentrant whenNotPaused returns (uint256 amount) {
        amount = claimableReferralYes[msg.sender];
        if (amount == 0) revert NothingToClaim();
        claimableReferralYes[msg.sender] = 0;
        accounting.referralLiabilityYes -= amount;
        _claimDomains(false);
        emit ReferralClaimed(msg.sender, amount);
    }

    function claimMarketingPromotion() external nonReentrant whenNotPaused returns (uint256 amount) {
        amount = claimablePromotionYes[msg.sender];
        if (amount == 0) revert NothingToClaim();
        claimablePromotionYes[msg.sender] = 0;
        promotionLiabilityYes -= amount;
        _claimDomains(true);
        emit MarketingPromotionClaimed(msg.sender, amount);
    }

    function _claimDomains(bool promotion) private {
        for (uint8 mode = 1; mode <= 2; ++mode) {
            uint256 amount = promotion ? domainPromotionYes[mode][msg.sender] : domainReferralYes[mode][msg.sender];
            if (amount == 0) continue;
            if (promotion) { domainPromotionYes[mode][msg.sender] = 0; domains[mode].promotionLiabilityYes -= amount; }
            else { domainReferralYes[mode][msg.sender] = 0; domains[mode].referralLiabilityYes -= amount; }
            _transferDomain(mode, msg.sender, amount);
        }
    }

    function _createOrder(
        uint256 yesIn,
        uint16 termDays,
        YESUsdReferralPath.Path calldata path,
        uint64 deadline,
        bytes32 nonce,
        bytes calldata proof
    ) private returns (uint256 id) {
        (id,) = _createOrderAtPrice(yesIn, termDays, path, deadline, nonce, proof, msg.sig == this.renewAndReleaseMaturePosition.selector, 0, formalOracle.entryPriceUsd());
    }

    function _createOrderAtPrice(
        uint256 yesIn, uint16 termDays, YESUsdReferralPath.Path calldata path,
        uint64 deadline, bytes32 nonce, bytes calldata proof,
        bool internalRollover, uint256 originalPrincipalUsd, uint256 price
    ) private returns (uint256 id, uint256 allocatedOrRemovedYes) {
        if (entryMode == 0) revert DomainClosed();
        // Admission requires an existing canonical incoming referral. No rank,
        // USDT history, membership whitelist, monthly quota or indirect ancestor gate.
        // The mature verifier and fixed adapter still validate the exact nonempty path.
        if (path.count == 0) revert QualificationNotMet();
        _assertYesToken();
        _assertFormalOracle();
        _assertFormalPolicy();
        _assertCapacityReserveConfig();
        _assertPositionSnapshotStore();
        _assertCommunityEligibility();
        if (yesIn == 0) revert ZeroAmount();
        if (price == 0) revert RealtimeSettlementPriceUnavailable();
        // New funding is qualified from actual YES at the current entry price. A renewal has
        // already qualified its immutable old USD principal and only ceils YES for accounting.
        YESMiningV34V35Math.EntrySnapshot memory entry = _snapshotEntry(
            yesIn, price, termDays, internalRollover ? originalPrincipalUsd : 0
        );
        if (entryMode == 1) {
            if (communityEnteredUsd + entry.principalUsd > communityMaxUsd || communityOrders + 1 > communityMaxOrders)
                revert CommunityBudgetUnconfirmed();
            if (!communityMember[msg.sender]) {
                if (++communityUsers > communityMaxUsers) revert CommunityBudgetUnconfirmed();
                communityMember[msg.sender] = true;
            }
            communityEnteredUsd += entry.principalUsd; communityOrders++;
        }
        bytes32 pathHash = keccak256(abi.encode(path.ancestors, path.levels, path.eligible, path.count, path.userLevel));
        if (uint8(uint256(nonce) >> 248) != entryMode) revert DomainMismatch();
        if (deadline < block.timestamp) revert QualificationNotMet();
        if (consumedNonces[msg.sender][nonce]) revert NonceAlreadyConsumed(msg.sender, nonce);
        consumedNonces[msg.sender][nonce] = true;
        referralVerifier.consume(msg.sender, pathHash, deadline, nonce, proof);
        YESUsdReferralPath.Path memory normalizedPath = communityEligibility.normalizePath(path);
        // Fixed read-only adapter validates canonical topology/qualification and exact V4 rank delta.
        // No communityEligibility.recordMiningOrder / membership/level/tree mutation.
        YESMiningReferralAllocation.Result memory referral = YESMiningV35ReferralEligibilityFilter.calculateAndFilter(
            address(communityEligibility), msg.sender, normalizedPath, yesIn, entry.referral
        );
        (YESMiningEntryAllocation.Amounts memory amounts, uint256 marketingPromotion) = _collectAndReserve(yesIn, entry, referral, internalRollover);

        id = nextPositionId++;
        uint64 startedAt = uint64(block.timestamp);
        // This is an entry-time policy snapshot: later governance changes never rewrite existing orders.
        bool renewalRequired = formalPolicyConfig.policy().maturityRenewalRequired;
        positions[id] = Position({
            owner: msg.sender,
            yesIn: yesIn,
            entryPriceUsd: price,
            principalUsd: entry.principalUsd,
            totalRewardUsd: entry.principalUsd * entry.totalRewardBps / BPS,
            claimedRewardUsd: 0,
            stressLiabilityYes: entry.stressLiabilityYes,
            capacityReservePriceUsd: entry.capacityReservePriceUsd,
            startedAt: startedAt,
            maturesAt: startedAt + entry.durationSeconds,
            termDays: termDays,
            yieldFeeBps: entry.settlement.yieldFeeBps,
            yieldFeeRecipient: entry.settlement.yieldFeeRecipient,
            packedYieldFeeDistribution: entry.packedYieldFeeDistribution,
            maturityRenewalRequired: renewalRequired,
            principalReleased: false
        });
        positionMode[id] = entryMode;
        _recordReferralQualifyingOrder(id, msg.sender);
        positionPrincipalLiabilityYes[id] = (entry.principalUsd * WAD + price - 1) / price;
        positionRewardLiabilityYes[id] = entry.stressLiabilityYes - positionPrincipalLiabilityYes[id];
        positionSnapshotStore.recordPositionSnapshot(id, entry.allocation, entry.referral, normalizedPath);
        domains[entryMode].stressLiabilityYes += entry.stressLiabilityYes;
        domains[entryMode].principalLiabilityYes += positionPrincipalLiabilityYes[id];
        domains[entryMode].rewardLiabilityYes += positionRewardLiabilityYes[id];
        accounting.stressLiabilityYes += entry.stressLiabilityYes;
        accounting.livePrincipalUsd += entry.principalUsd;
        accounting.liveRewardUsd += entry.principalUsd * entry.totalRewardBps / BPS;
        _accrue(id, referral.breakdown);
        _accrueMarketingPromotion(id, promotionTreasury, marketingPromotion);
        if (amounts.pullBurn != 0) { _transferDomain(entryMode, entry.allocation.pullBurnRecipient, amounts.pullBurn); emit PullBurnPaid(id, entry.allocation.pullBurnRecipient, amounts.pullBurn); }
        if (amounts.multisigPayout != 0) { _transferDomain(entryMode, entry.allocation.multisigPayoutRecipient, amounts.multisigPayout); emit MultisigPayoutPaid(id, entry.allocation.multisigPayoutRecipient, amounts.multisigPayout); }
        emit MiningOrderCreated(id, msg.sender, yesIn, entry.principalUsd, termDays, entry.stressLiabilityYes);
        allocatedOrRemovedYes = amounts.pullBurn + amounts.referralLiability + amounts.multisigPayout;
        emit EntryFundingSnapshot(id, internalRollover, internalRollover ? 0 : yesIn, yesIn,
            amounts.retainedPayout, allocatedOrRemovedYes,
            yesToken.balanceOf(address(this)));
    }

    /// @dev Collects every entry-time configuration snapshot, including the capacity-only reserve price.
    function _snapshotEntry(uint256 yesIn, uint256 price, uint16 termDays, uint256 rolloverPrincipalUsd)
        private view returns (YESMiningV34V35Math.EntrySnapshot memory entry) {
        if (address(mathematics).codehash != MATH_CODE_HASH) revert InvalidMathematics();
        entry = mathematics.snapshotEntry(yesIn, price, termDays, entryMode, rolloverPrincipalUsd,
            address(allocationConfig), address(settlementConfig));
        // Both new modes use the approved fee multisig; imported historical snapshots stay unchanged.
        if (entry.settlement.yieldFeeRecipient != 0x4a023bdF83E24d51900c1820D07CEca00c2E8f09) revert InvalidSettlementSnapshot();
    }

    function _collectAndReserve(
       uint256 yesIn,
        YESMiningV34V35Math.EntrySnapshot memory entry,
        YESMiningReferralAllocation.Result memory referral,
        bool internalRollover
    ) private returns (YESMiningEntryAllocation.Amounts memory amounts, uint256 marketingPromotion) {
        amounts = YESMiningEntryAllocation.calculate(yesIn, entry.allocation);
        uint256 beforeBalance = yesToken.balanceOf(address(this));
        if (!internalRollover) {
            uint256 beforeUser = yesToken.balanceOf(msg.sender);
            yesToken.safeTransferFrom(msg.sender, address(this), yesIn);
            if (yesToken.balanceOf(address(this)) - beforeBalance != yesIn
                || beforeUser - yesToken.balanceOf(msg.sender) != yesIn) revert FeeOnTransferUnsupported();
        } else if (yesToken.balanceOf(address(this)) != beforeBalance) revert FeeOnTransferUnsupported();
        // Internal principal was already in balance: do NOT add it as synthetic reserve inflow.
        if (!internalRollover) domains[entryMode].yesBalance += yesIn;
        uint256 currentReserve = _availablePayoutReserve(entryMode);
        marketingPromotion = amounts.referralLiability - referral.breakdown.allocated;
        uint256 removedOrReserved = amounts.pullBurn + amounts.multisigPayout + referral.breakdown.allocated + marketingPromotion;
        if (removedOrReserved > currentReserve) revert InsufficientReserve(removedOrReserved, currentReserve);
        YESMiningReserve.assertCapacity(domains[entryMode].stressLiabilityYes, entry.stressLiabilityYes, currentReserve - removedOrReserved);
        uint256 globalProtected = accounting.referralLiabilityYes + promotionLiabilityYes + accounting.stressLiabilityYes;
        if (yesToken.balanceOf(address(this)) < globalProtected + removedOrReserved + entry.stressLiabilityYes)
            revert InsufficientReserve(globalProtected + removedOrReserved + entry.stressLiabilityYes, yesToken.balanceOf(address(this)));
    }

    function _consumeMatureRenewalQualifier(uint256 targetId, uint256 qualifierId, uint256 requiredUsd, uint64 notBefore) private {
        if (qualifierId <= targetId) revert QualifyingPositionNotNewer(targetId, qualifierId);
        Position storage qualifier = positions[qualifierId];
        if (positionMode[qualifierId] != positionMode[targetId]) revert DomainMismatch();
        if (qualifier.owner != msg.sender || qualifier.principalReleased) revert QualificationNotMet();
        if (notBefore != 0 && qualifier.startedAt < notBefore) revert QualifyingPositionNotNewer(targetId, qualifierId);
        uint256 consumed = positionSnapshotStore.qualifierConsumedByPlusOne(qualifierId);
        if (consumed != 0) revert QualifyingPositionAlreadyConsumed(qualifierId, consumed - 1);
        if (qualifier.principalUsd < requiredUsd) {
            revert QualifyingPrincipalTooSmall(requiredUsd, qualifier.principalUsd);
        }
        positionSnapshotStore.recordQualificationSnapshot(qualifierId, targetId + 1, 2);
        emit QualificationConsumed(qualifierId, targetId, 2, requiredUsd, qualifier.principalUsd);
    }

    function _settleFull(uint256 positionId, Position storage target, uint256 price) private returns (uint256 yesOut) {
        // Only the two protected external entry gates call this private routine.
        // Operation is deliberately derived dynamically to avoid compiler boolean-specialized copies.
        bool internalRollover = msg.sig == this.renewAndReleaseMaturePosition.selector;
        // Entry gates require true for renewal and false for direct release.
        // One shared mature settlement path preserves those original V3 policies.
        // Rollover is an explicit operation; old community direct exit never silently renews.
        _consumePrincipal(positionId, target);
        uint256 remainingRewardUsd = target.totalRewardUsd - target.claimedRewardUsd;
        target.claimedRewardUsd = target.totalRewardUsd;
        accounting.livePrincipalUsd -= target.principalUsd;
        accounting.liveRewardUsd -= remainingRewardUsd;
        uint256 feeUsd;
        (yesOut, feeUsd) = _payPrincipalAndYield(positionId, target, remainingRewardUsd, price, internalRollover);
        _releaseStress(positionId, target, target.principalUsd + remainingRewardUsd);
        emit MaturePositionReleased(positionId, type(uint256).max, msg.sender, target.principalUsd, remainingRewardUsd, feeUsd, yesOut, price, internalRollover);
    }

    function _payPrincipalAndYield(uint256 positionId, Position storage target, uint256 rewardUsd, uint256 price, bool internalRollover)
        private returns (uint256 yesOut, uint256 feeUsd)
    {
        YESMiningYieldFee.Split memory split = YESMiningYieldFee.split(rewardUsd, target.yieldFeeBps);
        feeUsd = split.feeUsd;
        uint256 feeYes = feeUsd * WAD / price;
        yesOut = _payoutUsd(positionId, target, (internalRollover ? 0 : target.principalUsd) + split.userRewardUsd,
            price, feeYes, target.principalUsd + rewardUsd);
        if (feeYes != 0) _distributeYieldFee(positionId, target, feeYes);
        emit YieldFeeCharged(positionId, feeUsd, feeYes);
    }

    function _consumePrincipal(uint256 id, Position storage target) private {
        _assertMature(id, target);
        if (target.principalReleased) revert PrincipalAlreadyReleased(id);
        target.principalReleased = true;
        _releaseReferralQualifyingOrder(id, target.owner);
    }

    function _assertMature(uint256 id, Position storage target) private view {
        if (block.timestamp < target.maturesAt) revert NotMatured(id, target.maturesAt);
    }


    function _owned(uint256 id) private view returns (Position storage target) {
        target = positions[id];
        if (target.owner == address(0)) revert PositionNotFound(id);
        if (target.owner != msg.sender) revert NotPositionOwner(id);
    }

    /// @dev V3 settlement is always based on the actual guarded real-time price. The capacity reserve
    ///      snapshot is never consulted here, so a price decline cannot trap USD principal.
    function _settlementPrice(Position storage) private view returns (uint256 price) {
        _assertFormalOracle();
        price = formalOracle.settlementPriceUsd();
        if (price == 0) revert RealtimeSettlementPriceUnavailable();
    }

    function _payoutUsd(uint256 positionId, Position storage target, uint256 usdAmount, uint256 price, uint256 extraYes, uint256 settledGrossUsd)
        private returns (uint256 yesOut)
    {
        if (price == 0) revert SettlementTooSmall();
        yesOut = usdAmount * WAD / price;
        uint256 required = yesOut + extraYes;
        uint256 balance = yesToken.balanceOf(address(this));
        Domain storage d = domains[positionMode[positionId]];
        uint256 totalPositionUsd = target.principalUsd + target.totalRewardUsd;
        uint256 plannedStressRelease = target.stressLiabilityYes * settledGrossUsd / totalPositionUsd;
        if (plannedStressRelease > target.stressLiabilityYes) plannedStressRelease = target.stressLiabilityYes;
        uint256 protectedAfter = accounting.referralLiabilityYes + promotionLiabilityYes
            + accounting.stressLiabilityYes - plannedStressRelease;
        uint256 spendable = balance > protectedAfter ? balance - protectedAfter : 0;
        uint256 domainProtected = d.referralLiabilityYes + d.promotionLiabilityYes + d.stressLiabilityYes - plannedStressRelease;
        uint256 domainSpendable = d.yesBalance > domainProtected ? d.yesBalance - domainProtected : 0;
        if (required > domainSpendable) revert DomainReserveInsufficient(positionMode[positionId], required, domainSpendable);
        if (yesOut == 0 || required > spendable) revert InsufficientReserve(required, spendable);
        _transferDomain(positionMode[positionId], msg.sender, yesOut);
    }

    function _distributeYieldFee(uint256 positionId, Position storage target, uint256 feeYes) private {
        // Yield fee cannot consume a referral nonce, accrue a reward, or invoke market router.
        domains[positionMode[positionId]].feePaidYes += feeYes;
        _transferDomain(positionMode[positionId], target.yieldFeeRecipient, feeYes);
    }

    function _releaseStress(uint256 positionId, Position storage target, uint256 settledUsd) private {
        uint256 totalPositionUsd = target.principalUsd + target.totalRewardUsd;
        uint256 released = target.stressLiabilityYes * settledUsd / totalPositionUsd;
        if (released > target.stressLiabilityYes) released = target.stressLiabilityYes;
        target.stressLiabilityYes -= released;
        accounting.stressLiabilityYes -= released;
        domains[positionMode[positionId]].stressLiabilityYes -= released;
        if (target.principalReleased && target.claimedRewardUsd == target.totalRewardUsd) {
            uint256 dust = target.stressLiabilityYes;
            target.stressLiabilityYes = 0;
            accounting.stressLiabilityYes -= dust;
            domains[positionMode[positionId]].stressLiabilityYes -= dust;
            domains[positionMode[positionId]].principalLiabilityYes -= positionPrincipalLiabilityYes[positionId];
            domains[positionMode[positionId]].rewardLiabilityYes -= positionRewardLiabilityYes[positionId];
            positionPrincipalLiabilityYes[positionId] = 0; positionRewardLiabilityYes[positionId] = 0;
        }
    }

    function _recordReferralQualifyingOrder(uint256 positionId, address owner_) private {
        // Only called once while creating a new position; no external order-import entry exists.
        uint256 next = unreleasedPrincipalOrderCount[owner_] + 1;
        unreleasedPrincipalOrderCount[owner_] = next;
        emit ReferralQualifyingOrderOpened(positionId, owner_, next);
        uint64 maturity = positions[positionId].maturesAt;
        if (maturity > latestReferralMaturesAt[owner_]) latestReferralMaturesAt[owner_] = maturity;
    }

    function _releaseReferralQualifyingOrder(uint256 positionId, address owner_) private {
        // _consumePrincipal first rejects already-released orders. Checked subtraction also
        // fails closed if the count invariant is ever violated; no duplicate per-order flag.
        uint256 current = unreleasedPrincipalOrderCount[owner_] - 1;
        unreleasedPrincipalOrderCount[owner_] = current;
        emit ReferralQualifyingOrderReleased(positionId, owner_, current);
    }

    function hasValidReferralOrder(address user) public view returns (bool) {
        return latestReferralMaturesAt[user] > block.timestamp;
    }

    function _accrue(uint256 id, YESUsdReferralPath.Breakdown memory breakdown) private {
        _credit(id, breakdown.direct, breakdown.directAmount, 0);
        _credit(id, breakdown.indirect, breakdown.indirectAmount, 1);
        _credit(id, breakdown.peer, breakdown.peerAmount, 3);
        for (uint8 i; i < breakdown.seepointCount; ++i) {
            _credit(id, breakdown.seepointRecipients[i], breakdown.seepointAmounts[i], 2);
        }
    }

    function _accrueMarketingPromotion(uint256 id, address recipient, uint256 amount) private {
        if (recipient == address(0) || amount == 0) return;
        positionSnapshotStore.recordPromotionRecipient(recipient);
        domainPromotionYes[entryMode][recipient] += amount;
        domains[entryMode].promotionLiabilityYes += amount;
        claimablePromotionYes[recipient] += amount;
        promotionLiabilityYes += amount;
        emit MarketingPromotionAccrued(id, recipient, amount);
    }

    function _credit(uint256 id, address recipient, uint256 amount, uint8 category) private {
        if (recipient == address(0) || amount == 0) return;
        positionSnapshotStore.recordReferralRecipient(recipient);
        domainReferralYes[entryMode][recipient] += amount;
        domains[entryMode].referralLiabilityYes += amount;
        claimableReferralYes[recipient] += amount;
        accounting.referralLiabilityYes += amount;
        emit ReferralAccrued(id, recipient, amount, category);
    }

    function _transferDomain(uint8 mode, address recipient, uint256 amount) private {
        uint256 available = domains[mode].yesBalance;
        if (amount > available) revert DomainReserveInsufficient(mode, amount, available);
        domains[mode].yesBalance = available - amount;
        _transferExact(recipient, amount);
        if (domains[1].yesBalance + domains[2].yesBalance > yesToken.balanceOf(address(this)))
            revert FeeOnTransferUnsupported();
    }

    function _transferExact(address recipient, uint256 amount) private {
        _assertYesToken();
        uint256 beforeRecipient = yesToken.balanceOf(recipient);
        uint256 beforeSource = yesToken.balanceOf(address(this));
        yesToken.safeTransfer(recipient, amount);
        uint256 received = yesToken.balanceOf(recipient) - beforeRecipient;
        uint256 removed = beforeSource - yesToken.balanceOf(address(this));
        if (received != amount) revert OutboundTransferShortfall(recipient, amount, received);
        if (removed != amount) revert OutboundTransferSourceDelta(amount, removed);
    }

    function _assertYesToken() private view {
        _validateIdentity(0, address(yesToken), yesTokenCodeHash);
    }

    function _assertFormalOracle() private view {
        _validateIdentity(1, address(formalOracle), formalOracleCodeHash);
    }

    function _assertFormalPolicy() private view {
        _validateIdentity(2, address(formalPolicyConfig), formalPolicyCodeHash);
    }

    function _assertCapacityReserveConfig() private view {
        _validateIdentity(3, address(capacityReserveConfig), capacityReserveConfigCodeHash);
    }

    function _assertPositionSnapshotStore() private view {
        _validateIdentity(4, address(positionSnapshotStore), positionSnapshotStoreCodeHash);
    }

    function _assertPostDeployDependencies() private view {
        // Read-only adapter must bind the same immutable verifier; no server fallback.
        if (communityEligibility.matureReferralVerifier() != address(referralVerifier)
            || communityEligibility.matureReferralVerifierCodeHash() != address(referralVerifier).codehash
            || address(referralVerifier).code.length == 0) revert PostDeployDependenciesInvalid();
    }

    function _assertCommunityEligibility() private view {
        bytes32 actual = address(communityEligibility).codehash;
        if (communityEligibilityCodeHash == bytes32(0) || actual != communityEligibilityCodeHash) {
            revert CommunityEligibilityCodeHashMismatch(communityEligibilityCodeHash, actual);
        }
        _assertPostDeployDependencies();
        address boundFinal = communityEligibility.miningFinal();
        if (boundFinal != address(this)) revert CommunityEligibilityFinalMismatch(address(this), boundFinal);
    }

    function _validateIdentity(uint8 kind, address target, bytes32 expected) private view {
        if (address(mathematics).codehash != MATH_CODE_HASH) revert PostDeployDependenciesInvalid();
        mathematics.validateIdentity(kind, target, expected, address(this), address(referralVerifier));
    }

    modifier onlyFormalOwner() {
        if (msg.sender != formalOwnerAddress) revert Unauthorized();
        _;
    }
}
