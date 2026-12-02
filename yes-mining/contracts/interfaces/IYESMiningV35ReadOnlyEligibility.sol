// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {YESUsdReferralPath} from "../libraries/YESUsdReferralPath.sol";
import {YESMiningV35V3ReferralAllocation} from "../libraries/YESMiningV35V3ReferralAllocation.sol";

/// @notice V4 adapter boundary for the existing shared 20-slot referral source.
/// @dev A compliant implementation must only read the mature source, use the
///      Direct/Indirect/V1–V10 economic prefix, and reject path drift. It has no
///      create/rebind/reorder/root authority.
interface IYESMiningV35ReadOnlyEligibility {
    function miningFinal() external view returns (address);
    /// @notice Immutable mature verifier identity pinned by the read-only adapter.
    function matureReferralVerifier() external view returns (address);
    /// @notice Code hash of the immutable mature verifier identity.
    function matureReferralVerifierCodeHash() external view returns (bytes32);
    function normalizePath(YESUsdReferralPath.Path calldata path) external view returns (YESUsdReferralPath.Path memory normalized);
    function calculate(
        YESUsdReferralPath.Path calldata path,
        address staker,
        uint256 yesIn,
        YESMiningV35V3ReferralAllocation.Snapshot calldata snapshot
    ) external view returns (YESMiningV35V3ReferralAllocation.Result memory result);
}
