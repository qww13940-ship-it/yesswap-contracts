// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESMiningDirectReserveRealtimeOracle} from "./YESMiningDirectReserveRealtimeOracle.sol";
import {IYESMiningV35ReadOnlyEligibility} from "./interfaces/IYESMiningV35ReadOnlyEligibility.sol";
import {V3PositionSnapshotStore} from "./migration/v3/V3PositionSnapshotStore.sol";

import {YESMiningV35EconomicsConfig} from "./YESMiningV35EconomicsConfig.sol";
import {YESMiningSettlementConfig} from "./YESMiningSettlementConfig.sol";
import {YESMiningEntryAllocation} from "./libraries/YESMiningEntryAllocation.sol";
import {YESMiningReferralAllocation} from "./libraries/YESMiningReferralAllocation.sol";
import {YESMiningV35V3ReferralAllocation} from "./libraries/YESMiningV35V3ReferralAllocation.sol";
import {YESUsdReferralPath} from "./libraries/YESUsdReferralPath.sol";

/// @notice UNDEPLOYED, stateless STATICCALL mathematics. No custody, ledger, tree, owner or delegatecall.
/// @dev Root and read-only adapter pin an immutable address AND this exact runtime hash.
contract YESMiningV34V35Math {
    struct EntrySnapshot {
        uint256 principalUsd;
        uint256 capacityReservePriceUsd;
        uint256 stressLiabilityYes;
        uint16 totalRewardBps;
        YESMiningEntryAllocation.Snapshot allocation;
        YESMiningSettlementConfig.Snapshot settlement;
        YESMiningReferralAllocation.Snapshot referral;
        uint64 packedYieldFeeDistribution;
        uint64 durationSeconds;
    }
    error OrderCapExceeded(uint256 usdValue);
    error InvalidTerm(uint16 termDays);
    error InvalidSettlementSnapshot();
    error RealtimeSettlementPriceUnavailable();

    function quoteEntry(uint256 yesIn, uint256 price, uint16 term, uint8 mode, uint256 rolloverPrincipalUsd)
        public pure returns (uint256 principalUsd, uint256 stressLiabilityYes, uint16 totalRewardBps, uint64 durationSeconds)
    {
        if (price == 0) revert RealtimeSettlementPriceUnavailable();
        uint256 minUsd = mode == 1 ? 0.01e18 : 100e18;
        uint256 maxUsd = mode == 1 ? 0.05e18 : 500e18;
        if (mode != 1 && mode != 2) revert InvalidSettlementSnapshot();
        if (term != 50 && term != 100 && term != 200) revert InvalidTerm(term);
        durationSeconds = mode == 1 ? uint64(term) * 432 / 50 : uint64(term) * 1 days;
        totalRewardBps = term * 100;
        if (rolloverPrincipalUsd != 0) principalUsd = rolloverPrincipalUsd;
        else {
            uint256 capYes = (maxUsd * 1e18 + price - 1) / price;
            if (yesIn >= capYes) {
                if (yesIn != capYes) revert OrderCapExceeded(yesIn * price / 1e18);
                principalUsd = maxUsd;
            } else principalUsd = yesIn * price / 1e18;
        }
        if (principalUsd < minUsd || principalUsd > maxUsd) revert OrderCapExceeded(principalUsd);
        uint256 obligation = principalUsd + principalUsd * totalRewardBps / 10000;
        stressLiabilityYes = (obligation * 1e18 + price - 1) / price;
    }

    /// @notice Assemble only immutable entry data. Root supplies fixed config pointers and price.
    function snapshotEntry(uint256 yesIn, uint256 price, uint16 termDays, uint8 mode, uint256 rolloverPrincipalUsd,
        address economics, address settlement) external view returns (EntrySnapshot memory entry) {
        (entry.principalUsd, entry.stressLiabilityYes, entry.totalRewardBps, entry.durationSeconds) = quoteEntry(yesIn, price, termDays, mode, rolloverPrincipalUsd);
        entry.capacityReservePriceUsd = price;
        (entry.allocation, entry.referral) = YESMiningV35EconomicsConfig(economics).validatedSnapshot();
        entry.settlement = YESMiningSettlementConfig(settlement).settlement();
        if (entry.settlement.yieldFeeBps != 3000 || entry.settlement.yieldFeeRecipient == address(0)) revert InvalidSettlementSnapshot();
        if (entry.capacityReservePriceUsd != price || entry.totalRewardBps != termDays * 100
            || entry.durationSeconds != (mode == 1 ? uint64(termDays) * 432 / 50 : uint64(termDays) * 1 days)) revert InvalidSettlementSnapshot();
    }

    error YesTokenCodeHashMismatch(bytes32 expected, bytes32 actual);
    error FormalOracleCodeHashMismatch(bytes32 expected, bytes32 actual);
    error DirectReserveIdentityMismatch();
    error FormalPolicyCodeHashMismatch(bytes32 expected, bytes32 actual);
    error CapacityReserveConfigCodeHashMismatch(bytes32 expected, bytes32 actual);
    error PostDeployDependenciesInvalid();
    error CommunityEligibilityCodeHashMismatch(bytes32 expected, bytes32 actual);
    error CommunityEligibilityFinalMismatch(address expected, address actual);

    /// @notice Read-only guards; caller Root supplies its immutable identities, never wallet-controlled pointers.
    function validateIdentity(uint8 kind, address target, bytes32 expected, address root, address verifier) external view {
        bytes32 actual = target.codehash;
        if (kind == 0) {
            if (expected == bytes32(0) || actual != expected) revert YesTokenCodeHashMismatch(expected, actual);
        } else if (kind == 1) {
            if (expected == bytes32(0) || actual != expected) revert FormalOracleCodeHashMismatch(expected, actual);
            YESMiningDirectReserveRealtimeOracle source = YESMiningDirectReserveRealtimeOracle(target);
            address yes = 0xc22955b28e092060BC5D1E1F3b9d4dcd81091111;
            if (!source.FORMAL_SETTLEMENT_MODE() || !source.DIRECT_RESERVE_REALTIME_MODE()
                || source.settlementToken() != yes || source.pricedToken() != yes
                || source.usdt() != 0x55d398326f99059fF775485246999027B3197955)
                revert DirectReserveIdentityMismatch();
        } else if (kind == 2) {
            if (expected == bytes32(0) || actual != expected) revert FormalPolicyCodeHashMismatch(expected, actual);
        } else if (kind == 3) {
            if (actual != expected) revert CapacityReserveConfigCodeHashMismatch(expected, actual);
        } else if (kind == 4) {
            if (actual != expected || V3PositionSnapshotStore(target).source() != root) revert PostDeployDependenciesInvalid();
        } else revert PostDeployDependenciesInvalid();
    }
}
