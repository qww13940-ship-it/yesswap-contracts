// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Pure order-level allocation snapshot for the un-deployed YES mining Final.
/// @dev The retained payout portion remains in Final; this library never transfers assets.
library YESMiningEntryAllocation {
    uint16 internal constant BPS = 10_000;

    struct Snapshot {
        uint16 pullBurnBps;
        uint16 referralBps;
        uint16 multisigPayoutBps;
        uint16 retainedPayoutBps;
        address pullBurnRecipient;
        address multisigPayoutRecipient;
    }

    struct Amounts {
        uint256 pullBurn;
        uint256 referralLiability;
        uint256 multisigPayout;
        uint256 retainedPayout;
    }

    error InvalidAllocation();

    function validate(Snapshot memory snapshot) internal pure {
        if (
            uint256(snapshot.pullBurnBps) + snapshot.referralBps + snapshot.multisigPayoutBps + snapshot.retainedPayoutBps != BPS
                || snapshot.pullBurnRecipient == address(0)
                || snapshot.multisigPayoutRecipient == address(0)
        ) revert InvalidAllocation();
    }

    function calculate(uint256 yesIn, Snapshot memory snapshot) internal pure returns (Amounts memory amounts) {
        validate(snapshot);
        amounts.pullBurn = yesIn * snapshot.pullBurnBps / BPS;
        amounts.referralLiability = yesIn * snapshot.referralBps / BPS;
        amounts.multisigPayout = yesIn * snapshot.multisigPayoutBps / BPS;
        amounts.retainedPayout = yesIn - amounts.pullBurn - amounts.referralLiability - amounts.multisigPayout;
    }
}
