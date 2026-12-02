// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESUsdReferralPath} from "./YESUsdReferralPath.sol";

/// @notice V3.5 copy of the V4 pure rank-delta market-pool allocation policy over the shared path's 12-slot economic prefix.
/// @dev Configurable 6/4/10/2 defaults, physical direct/indirect and staker-level
///      first eligible peer once; differential budget spans V1-V10 evenly.
///      No tree, custody, qualification state or write path is introduced.
library YESMiningV35V3ReferralAllocation {
    uint16 internal constant BPS = 10_000;
    uint8 internal constant ECONOMIC_SLOTS = 12;
    uint8 internal constant ECONOMIC_LEVELS = 10;

    struct Snapshot { uint16 directBps; uint16 indirectBps; uint16 seepointBps; uint16 peerBps; }
    struct Result { YESUsdReferralPath.Breakdown breakdown; uint256 unallocated; }

    error InvalidReferralSchedule();

    function totalBps(Snapshot memory snapshot) internal pure returns (uint16) {
        return snapshot.directBps + snapshot.indirectBps + snapshot.seepointBps + snapshot.peerBps;
    }

    function validate(Snapshot memory snapshot) internal pure {
        if (snapshot.directBps > BPS || snapshot.indirectBps > BPS || snapshot.seepointBps > BPS || snapshot.peerBps > BPS
            || uint256(snapshot.directBps) + snapshot.indirectBps + snapshot.seepointBps + snapshot.peerBps > BPS)
            revert InvalidReferralSchedule();
    }

    function calculate(YESUsdReferralPath.Path memory path, address staker, uint256 yesIn, Snapshot memory snapshot)
        public
        pure
        returns (Result memory result)
    {
        validate(snapshot);
        if (path.count > 20) revert YESUsdReferralPath.InvalidAncestorCount(path.count);
        YESUsdReferralPath.Path memory economic;
        economic.count = path.count > ECONOMIC_SLOTS ? ECONOMIC_SLOTS : path.count;
        for (uint8 i; i < economic.count; ++i) {
            economic.ancestors[i] = path.ancestors[i];
            if (path.levels[i] <= ECONOMIC_LEVELS) economic.levels[i] = path.levels[i];
            economic.eligible[i] = path.eligible[i] && path.levels[i] <= ECONOMIC_LEVELS && (i < 2 || economic.levels[i] != 0);
        }
        YESUsdReferralPath.validate(economic, staker);

        // Reuse physical direct/indirect without legacy highest-level peer economics.
        uint16[4] memory split = [snapshot.directBps, snapshot.indirectBps, uint16(0), uint16(0)];
        result.breakdown = YESUsdReferralPath.calculate(economic, yesIn, split);
        result.breakdown.peer = address(0);
        if (path.userLevel != 0 && path.userLevel <= ECONOMIC_LEVELS) {
            for (uint8 i; i < economic.count; ++i) {
                if (!economic.eligible[i] || economic.levels[i] != path.userLevel) continue;
                result.breakdown.peer = economic.ancestors[i];
                result.breakdown.peerAmount = yesIn * snapshot.peerBps / BPS;
                result.breakdown.allocated += result.breakdown.peerAmount;
                break;
            }
        }
        uint8 seenLevel;
        for (uint8 i; i < economic.count; ++i) {
            if (!economic.eligible[i] || economic.levels[i] <= seenLevel) continue;
            uint8 delta = economic.levels[i] - seenLevel;
            seenLevel = economic.levels[i];
            uint256 allocation = (yesIn * snapshot.seepointBps * delta) / (uint256(BPS) * ECONOMIC_LEVELS);
            if (allocation == 0) continue;
            uint8 slot = result.breakdown.seepointCount++;
            result.breakdown.seepointRecipients[slot] = economic.ancestors[i];
            result.breakdown.seepointAmounts[slot] = allocation;
            result.breakdown.allocated += allocation;
        }
        uint256 pool = yesIn * totalBps(snapshot) / BPS;
        result.unallocated = pool - result.breakdown.allocated;
    }
}
