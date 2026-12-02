// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Validates the four category proportions copied into each YESMining order.
library YESMiningYieldFeeDistribution {
    uint16 internal constant BPS = 10_000;

    struct Snapshot {
        uint16 directBps;
        uint16 indirectBps;
        uint16 differentialBps;
        uint16 pullBurnBps;
    }

    error InvalidYieldFeeDistribution();

    function totalBps(Snapshot memory snapshot) internal pure returns (uint256) {
        return uint256(snapshot.directBps) + snapshot.indirectBps + snapshot.differentialBps + snapshot.pullBurnBps;
    }

    function validate(Snapshot memory snapshot) internal pure {
        if (totalBps(snapshot) != BPS) revert InvalidYieldFeeDistribution();
    }

    function pack(Snapshot memory snapshot) internal pure returns (uint64) {
        validate(snapshot);
        return uint64(snapshot.directBps) | (uint64(snapshot.indirectBps) << 16) | (uint64(snapshot.differentialBps) << 32) | (uint64(snapshot.pullBurnBps) << 48);
    }

    function unpack(uint64 packed) internal pure returns (Snapshot memory snapshot) {
        snapshot.directBps = uint16(packed);
        snapshot.indirectBps = uint16(packed >> 16);
        snapshot.differentialBps = uint16(packed >> 32);
        snapshot.pullBurnBps = uint16(packed >> 48);
        validate(snapshot);
    }

}
