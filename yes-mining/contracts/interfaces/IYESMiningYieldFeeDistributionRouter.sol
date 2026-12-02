// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {YESUsdReferralPath} from "../libraries/YESUsdReferralPath.sol";
import {YESMiningYieldFeeDistribution} from "../libraries/YESMiningYieldFeeDistribution.sol";

interface IYESMiningYieldFeeDistributionRouter {
    function distribute(
        IERC20 token,
        address staker,
        YESUsdReferralPath.Path calldata path,
        uint256 feeYes,
        YESMiningYieldFeeDistribution.Snapshot calldata snapshot,
        address pullBurnRecipient
    ) external;
}
