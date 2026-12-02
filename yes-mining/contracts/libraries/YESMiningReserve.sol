// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Pure worst-case reserve calculation for the future YES mining Final.
library YESMiningReserve {
    uint256 internal constant WAD = 1e18;
    uint16 internal constant BPS = 10_000;
    uint16 internal constant MAX_TOTAL_REWARD_BPS = 20_000;

    error InvalidPrice();
    error StressCapacityExceeded(uint256 required, uint256 capacity);

    function stressLiabilityYes(uint256 principalUsd, uint16 termDays, uint16 totalRewardBps, uint256 worstCasePriceUsdWad)
        internal
        pure
        returns (uint256)
    {
        if (principalUsd == 0 || termDays == 0 || totalRewardBps > MAX_TOTAL_REWARD_BPS || worstCasePriceUsdWad == 0) revert InvalidPrice();
        uint256 maturityUsd = principalUsd + principalUsd * totalRewardBps / BPS;
        return maturityUsd * WAD / worstCasePriceUsdWad;
    }

    function assertCapacity(uint256 existingStressYes, uint256 addedStressYes, uint256 availableReserveYes) internal pure {
        uint256 required = existingStressYes + addedStressYes;
        if (required > availableReserveYes) revert StressCapacityExceeded(required, availableReserveYes);
    }
}
