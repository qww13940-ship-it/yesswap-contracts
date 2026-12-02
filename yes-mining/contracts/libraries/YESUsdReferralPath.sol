// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Pure full-path referral calculation for the independent YES stake candidate.
/// @dev The server signs the canonical YESswap path; this library independently derives the
///      2% direct / 1.33% indirect / 6% see-point / 0.67% peer split from that full path.
library YESUsdReferralPath {
    uint8 internal constant MAX_DEPTH = 20;
    uint8 internal constant MAX_LEVEL = 18;
    uint16 internal constant BPS = 10_000;
    uint16 internal constant DEFAULT_DIRECT_BPS = 200;
    uint16 internal constant DEFAULT_INDIRECT_BPS = 133;
    uint16 internal constant DEFAULT_SEEPOINT_BPS = 600;
    uint16 internal constant DEFAULT_PEER_BPS = 67;

    struct Path {
        address[20] ancestors;
        uint8[20] levels;
        bool[20] eligible;
        uint8 count;
        uint8 userLevel;
    }

    struct Breakdown {
        address direct;
        uint256 directAmount;
        address indirect;
        uint256 indirectAmount;
        address peer;
        uint256 peerAmount;
        address[20] seepointRecipients;
        uint256[20] seepointAmounts;
        uint8 seepointCount;
        uint256 allocated;
    }

    error InvalidAncestorCount(uint8 count);
    error InvalidAncestor(uint8 index);
    error InvalidAncestorLevel(uint8 index, uint8 level);
    error DuplicateAncestor(uint8 first, uint8 second);
    error InvalidTrailingAncestor(uint8 index);

    /// @notice Reject malformed paths before using any signed relation for an economic allocation.
    function validate(Path memory path, address staker) internal pure {
        if (path.count > MAX_DEPTH) revert InvalidAncestorCount(path.count);
        if (path.userLevel > MAX_LEVEL) revert InvalidAncestorLevel(MAX_DEPTH, path.userLevel);
        for (uint8 i; i < MAX_DEPTH; ++i) {
            if (i >= path.count) {
                if (path.ancestors[i] != address(0) || path.levels[i] != 0 || path.eligible[i]) {
                    revert InvalidTrailingAncestor(i);
                }
                continue;
            }
            address ancestor = path.ancestors[i];
            if (ancestor == address(0) || ancestor == staker) revert InvalidAncestor(i);
            if (path.levels[i] > MAX_LEVEL) revert InvalidAncestorLevel(i, path.levels[i]);
            for (uint8 j; j < i; ++j) {
                if (ancestor == path.ancestors[j]) revert DuplicateAncestor(j, i);
            }
        }
    }

    /// @notice Calculate the same four referral categories as the USDT path, normalized into 10%.
    /// @dev See-point budget is distributed to every eligible level increase from the closest ancestor
    ///      upward. The 6% budget is scaled by 18 possible levels and any rounding remainder is unallocated.
    function calculate(Path memory path, uint256 amount, uint16[4] memory categoryBps)
        internal
        pure
        returns (Breakdown memory out)
    {
        uint8 maxLevel;
        uint8 highestIndex = MAX_DEPTH;

        for (uint8 i; i < path.count; ++i) {
            if (!path.eligible[i]) continue;
            if (path.levels[i] > maxLevel) {
                maxLevel = path.levels[i];
                highestIndex = i;
            }
        }

        // 直推、间推属于物理代数，不得跳过未激活层后压缩给更高层。
        // 未激活层仅失去自身类别，不改变后续祖先的物理位置。
        if (path.count > 0 && path.eligible[0]) {
            out.direct = path.ancestors[0];
            out.directAmount = (amount * categoryBps[0]) / BPS;
            out.allocated += out.directAmount;
        }
        if (path.count > 1 && path.eligible[1]) {
            out.indirect = path.ancestors[1];
            out.indirectAmount = (amount * categoryBps[1]) / BPS;
            out.allocated += out.indirectAmount;
        }

        if (highestIndex != MAX_DEPTH && maxLevel >= 2) {
            for (uint8 j = highestIndex + 1; j < path.count; ++j) {
                if (path.eligible[j] && path.levels[j] == maxLevel) {
                    out.peer = path.ancestors[j];
                    out.peerAmount = (amount * categoryBps[3]) / BPS;
                    out.allocated += out.peerAmount;
                    break;
                }
            }
        }

        uint8 seenLevel;
        for (uint8 i; i < path.count; ++i) {
            if (!path.eligible[i] || path.levels[i] <= seenLevel) continue;
            uint8 capped = path.levels[i] > MAX_LEVEL ? MAX_LEVEL : path.levels[i];
            uint8 previous = seenLevel > MAX_LEVEL ? MAX_LEVEL : seenLevel;
            uint8 delta = capped > previous ? capped - previous : 0;
            seenLevel = path.levels[i];
            if (delta == 0) continue;
            uint256 allocation = (amount * categoryBps[2] * delta) / (uint256(BPS) * MAX_LEVEL);
            if (allocation == 0) continue;
            uint8 slot = out.seepointCount++;
            out.seepointRecipients[slot] = path.ancestors[i];
            out.seepointAmounts[slot] = allocation;
            out.allocated += allocation;
        }
    }
}
