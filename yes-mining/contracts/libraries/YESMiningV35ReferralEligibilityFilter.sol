// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESUsdReferralPath} from "./YESUsdReferralPath.sol";
import {YESMiningReferralAllocation} from "./YESMiningReferralAllocation.sol";
import {YESMiningV35V3ReferralAllocation} from "./YESMiningV35V3ReferralAllocation.sol";
import {IYESMiningV35ReadOnlyEligibility} from "../interfaces/IYESMiningV35ReadOnlyEligibility.sol";

interface IYESMiningV35ReferralOrderRead {
    function hasValidReferralOrder(address user) external view returns (bool);
}

/// @notice Fixed linked implementation of the mature four-category valid-order filter.
/// @dev The call is linked at build time.  It reads the calling Root's existing public validity
///      getter and neither owns state nor changes recipient selection/economic inputs.
library YESMiningV35ReferralEligibilityFilter {
    function calculateAndFilter(
        address eligibility,
        address staker,
        YESUsdReferralPath.Path memory path,
        uint256 yesIn,
        YESMiningReferralAllocation.Snapshot memory snapshot
    ) public view returns (YESMiningReferralAllocation.Result memory result) {
        YESMiningV35V3ReferralAllocation.Snapshot memory v35 = YESMiningV35V3ReferralAllocation.Snapshot(
            snapshot.directBps, snapshot.indirectBps, snapshot.seepointBps, snapshot.peerBps
        );
        YESMiningV35V3ReferralAllocation.Result memory validated =
            IYESMiningV35ReadOnlyEligibility(eligibility).calculate(path, staker, yesIn, v35);
        result.breakdown = validated.breakdown;
        result.unallocated = validated.unallocated;
        YESUsdReferralPath.Breakdown memory breakdown = result.breakdown;
        IYESMiningV35ReferralOrderRead root = IYESMiningV35ReferralOrderRead(address(this));
        uint256 withheld;
        if (breakdown.direct != address(0) && !root.hasValidReferralOrder(breakdown.direct)) {
            withheld += breakdown.directAmount;
            breakdown.direct = address(0);
            breakdown.directAmount = 0;
        }
        if (breakdown.indirect != address(0) && !root.hasValidReferralOrder(breakdown.indirect)) {
            withheld += breakdown.indirectAmount;
            breakdown.indirect = address(0);
            breakdown.indirectAmount = 0;
        }
        if (breakdown.peer != address(0) && !root.hasValidReferralOrder(breakdown.peer)) {
            withheld += breakdown.peerAmount;
            breakdown.peer = address(0);
            breakdown.peerAmount = 0;
        }
        for (uint8 i; i < breakdown.seepointCount; ++i) {
            address recipient = breakdown.seepointRecipients[i];
            if (recipient == address(0) || root.hasValidReferralOrder(recipient)) continue;
            withheld += breakdown.seepointAmounts[i];
            breakdown.seepointRecipients[i] = address(0);
            breakdown.seepointAmounts[i] = 0;
        }
        if (withheld != 0) {
            breakdown.allocated -= withheld;
            result.unallocated += withheld;
        }
        result.breakdown = breakdown;
        return result;
    }
}
