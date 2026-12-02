// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Mandatory provenance gate for a canonical YESswap referral-path snapshot.
/// @dev A mining order must revert if this verifier cannot prove the path; no user-supplied path is trusted alone.
interface IYESMiningReferralVerifier {
    function consume(address staker, bytes32 pathHash, uint64 deadline, bytes32 nonce, bytes calldata proof) external;
}
