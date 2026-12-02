// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IYESMiningFormalOracle} from "./interfaces/IYESMiningFormalOracle.sol";

interface IYESMiningDirectReservePair {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
}

interface IYESMiningDirectReserveFactory {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @notice Immutable Chain56 direct-reserve price Oracle for the formal YES/USDT Pancake V2 market.
/// @dev Pricing is exactly the mature USDT-staking redemption model: USD/YES = USDT reserve / YES reserve.
///      For the YES2 internal-test deployment, `settlementToken` is YES2 while `pricedToken` is formal YES.
///      YES2 is only the isolated settlement asset used during testing. There is no YES2↔YES conversion,
///      ratio, multiplier, storage, updater, owner, asset custody, transfer, approval, withdrawal or write method.
contract YESMiningDirectReserveRealtimeOracle is IYESMiningFormalOracle {
    uint256 public constant CHAIN56 = 56;
    uint256 private constant WAD = 1e18;

    bool public constant FORMAL_SETTLEMENT_MODE = true;
    bool public constant DIRECT_RESERVE_REALTIME_MODE = true;

    /// @notice Asset accepted and paid by the associated V3 Final. YES2 for internal testing; YES in formal production.
    address public immutable settlementToken;
    /// @notice Token whose USD market price is read from the fixed USDT pair. Formal YES in both internal and production profiles.
    address public immutable pricedToken;
    address public immutable usdt;
    address public immutable pair;
    address public immutable factory;

    bytes32 public immutable settlementTokenCodeHash;
    bytes32 public immutable pricedTokenCodeHash;
    bytes32 public immutable usdtCodeHash;
    bytes32 public immutable pairCodeHash;
    bytes32 public immutable factoryCodeHash;

    error UnsupportedChain(uint256 chainId);
    error ZeroAddress();
    error SourceIdentityMismatch(address subject, bytes32 expected, bytes32 actual);
    error PairIdentityMismatch(address actualFactory, address token0, address token1);
    error FactoryPairMismatch(address actualPair);
    error PriceUnavailable();

    constructor(
        address settlementToken_,
        address pricedToken_,
        address usdt_,
        address pair_,
        address factory_,
        bytes32 settlementTokenCodeHash_,
        bytes32 pricedTokenCodeHash_,
        bytes32 usdtCodeHash_,
        bytes32 pairCodeHash_,
        bytes32 factoryCodeHash_
    ) {
        if (block.chainid != CHAIN56) revert UnsupportedChain(block.chainid);
        if (
            settlementToken_ == address(0) || pricedToken_ == address(0) || usdt_ == address(0)
                || pair_ == address(0) || factory_ == address(0) || settlementTokenCodeHash_ == bytes32(0)
                || pricedTokenCodeHash_ == bytes32(0) || usdtCodeHash_ == bytes32(0) || pairCodeHash_ == bytes32(0)
                || factoryCodeHash_ == bytes32(0)
        ) revert ZeroAddress();

        settlementToken = settlementToken_;
        pricedToken = pricedToken_;
        usdt = usdt_;
        pair = pair_;
        factory = factory_;
        settlementTokenCodeHash = settlementTokenCodeHash_;
        pricedTokenCodeHash = pricedTokenCodeHash_;
        usdtCodeHash = usdtCodeHash_;
        pairCodeHash = pairCodeHash_;
        factoryCodeHash = factoryCodeHash_;
        _assertIdentity();
    }

    /// @notice Current USD price of one formal YES token, scaled by 1e18.
    /// @dev Reserve timestamps intentionally do not gate this direct quotation, matching StakeRedeemVaultV2.
    ///      Freshness is surfaced by the read-only deployment/admin panel rather than hidden by a fallback price.
    function realtimeSpotUsd() public view returns (uint256 priceUsdWad) {
        _assertIdentity();
        (uint112 reserve0, uint112 reserve1,) = IYESMiningDirectReservePair(pair).getReserves();
        if (reserve0 == 0 || reserve1 == 0) revert PriceUnavailable();
        return uint256(reserve0) * WAD / uint256(reserve1);
    }

    function entryPriceUsd() external view returns (uint256) { return realtimeSpotUsd(); }
    function settlementPriceUsd() external view returns (uint256) { return realtimeSpotUsd(); }

    function sourceIdentity()
        external
        view
        returns (
            address settlementAsset,
            address pricedAsset,
            address quoteToken,
            address sourcePair,
            address sourceFactory,
            bytes32 settlementHash,
            bytes32 pricedHash,
            bytes32 quoteHash,
            bytes32 sourcePairHash,
            bytes32 sourceFactoryHash
        )
    {
        return (
            settlementToken,
            pricedToken,
            usdt,
            pair,
            factory,
            settlementTokenCodeHash,
            pricedTokenCodeHash,
            usdtCodeHash,
            pairCodeHash,
            factoryCodeHash
        );
    }

    function _assertIdentity() private view {
        bytes32 actualSettlement = settlementToken.codehash;
        if (actualSettlement != settlementTokenCodeHash) {
            revert SourceIdentityMismatch(settlementToken, settlementTokenCodeHash, actualSettlement);
        }
        bytes32 actualPriced = pricedToken.codehash;
        if (actualPriced != pricedTokenCodeHash) {
            revert SourceIdentityMismatch(pricedToken, pricedTokenCodeHash, actualPriced);
        }
        bytes32 actualUsdt = usdt.codehash;
        if (actualUsdt != usdtCodeHash) {
            revert SourceIdentityMismatch(usdt, usdtCodeHash, actualUsdt);
        }
        bytes32 actualPair = pair.codehash;
        if (actualPair != pairCodeHash) {
            revert SourceIdentityMismatch(pair, pairCodeHash, actualPair);
        }
        bytes32 actualFactoryHash = factory.codehash;
        if (actualFactoryHash != factoryCodeHash) {
            revert SourceIdentityMismatch(factory, factoryCodeHash, actualFactoryHash);
        }
        IYESMiningDirectReservePair source = IYESMiningDirectReservePair(pair);
        address actualFactory = source.factory();
        address token0 = source.token0();
        address token1 = source.token1();
        if (actualFactory != factory || token0 != usdt || token1 != pricedToken) {
            revert PairIdentityMismatch(actualFactory, token0, token1);
        }
        address actualFactoryPair = IYESMiningDirectReserveFactory(factory).getPair(usdt, pricedToken);
        if (actualFactoryPair != pair) revert FactoryPairMismatch(actualFactoryPair);
    }
}
