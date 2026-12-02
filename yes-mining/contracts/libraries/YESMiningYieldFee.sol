// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Pure default yield-fee split for the un-deployed YES mining candidate.
library YESMiningYieldFee {
    uint16 internal constant BPS = 10_000;
    uint16 internal constant DEFAULT_FEE_BPS = 1_000;
    error InvalidFeeBps(uint16 bps);
    struct Split { uint256 userRewardUsd; uint256 feeUsd; }
    function split(uint256 grossRewardUsd, uint16 feeBps) internal pure returns (Split memory out) {
        if (feeBps > BPS) revert InvalidFeeBps(feeBps);
        out.feeUsd = grossRewardUsd * feeBps / BPS;
        out.userRewardUsd = grossRewardUsd - out.feeUsd;
    }
}
