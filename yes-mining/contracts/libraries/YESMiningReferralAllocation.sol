// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESUsdReferralPath} from "./YESUsdReferralPath.sol";

/// @notice Canonical 20-depth mining referral accounting: 4% direct, 2% indirect, 4% level-difference.
/// @dev The 4% level-difference category is distributed across at most 18 eligible level increases.
library YESMiningReferralAllocation {
    uint16 internal constant DIRECT_BPS = 400;
    uint16 internal constant INDIRECT_BPS = 200;
    uint16 internal constant LEVEL_DIFFERENCE_BPS = 400;
    uint16 internal constant PEER_BPS = 0;
    uint16 internal constant BPS = 10_000;

    struct Snapshot { uint16 directBps; uint16 indirectBps; uint16 seepointBps; uint16 peerBps; }

    struct Result {
        YESUsdReferralPath.Breakdown breakdown;
        uint256 unallocated;
    }

    error InvalidReferralSchedule();

    function totalBps(Snapshot memory snapshot) internal pure returns (uint16) { return snapshot.directBps + snapshot.indirectBps + snapshot.seepointBps + snapshot.peerBps; }
    function validate(Snapshot memory snapshot) internal pure {
        if (snapshot.peerBps != 0 || totalBps(snapshot) > BPS) revert InvalidReferralSchedule();
    }

    function calculateCategories(YESUsdReferralPath.Path memory path, uint256 amount, uint16 directBps, uint16 indirectBps, uint16 differentialBps)
        internal
        pure
        returns (YESUsdReferralPath.Breakdown memory)
    {
        uint16[4] memory split = [directBps, indirectBps, differentialBps, uint16(0)];
        return YESUsdReferralPath.calculate(path, amount, split);
    }

    function calculate(YESUsdReferralPath.Path memory path, address staker, uint256 yesIn, Snapshot memory snapshot) internal pure returns (Result memory result) {
        YESUsdReferralPath.validate(path, staker);
        validate(snapshot);
        result.breakdown = calculateCategories(path, yesIn, snapshot.directBps, snapshot.indirectBps, snapshot.seepointBps);
        uint256 pool = yesIn * totalBps(snapshot) / BPS;
        result.unallocated = pool - result.breakdown.allocated;
    }
}
