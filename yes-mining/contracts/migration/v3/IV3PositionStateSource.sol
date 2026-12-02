// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Canonical read/export surface of one fixed V3 Source Final.
/// @dev The state store uses this interface to derive migration records directly from source state.
interface IV3PositionStateSource {
    struct Position {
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
    }

    function getPosition(uint256 id) external view returns (Position memory);
    function formalOwner() external view returns (address);
    function paused() external view returns (bool);
    function migrationToken() external view returns (address);
    function exportMigrationAsset(address recipient, uint256 amount) external;
    function claimableReferralYes(address recipient) external view returns (uint256);
    function claimablePromotionYes(address recipient) external view returns (uint256);
}
