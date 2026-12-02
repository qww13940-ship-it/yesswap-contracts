// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Explicit formal YESMining realtime price interface.
/// @dev Both methods return guarded realtime YES/USD; implementations must enforce their declared
///      TWAP windows, freshness, route/liquidity, and deviation conditions before returning a quote.
interface IYESMiningFormalOracle {
    function FORMAL_SETTLEMENT_MODE() external pure returns (bool);
    function entryPriceUsd() external view returns (uint256);
    function settlementPriceUsd() external view returns (uint256);
}
