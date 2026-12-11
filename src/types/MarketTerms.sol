// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice Everything that differs between two markets. Set once, when the market is deployed.
/// @dev Percentages are in basis points (1 bp = 0.01%), except funding limits, which are scaled by 1e18.
struct MarketTerms {
    /// @dev Part of every token name of the market, such as BTC.
    string label;
    address asset;
    /// @dev Chainlink price of the asset in USD.
    address priceFeed;
    /// @dev Uniswap v3 pool of the asset and USDG.
    address pool;
    // Lighter market
    uint16 lighterMarket;
    uint8 lighterSizeDecimals;
    uint8 lighterPriceDecimals;
    /// @dev Equity over the value of a position below which Lighter liquidates it.
    uint16 maintenanceMarginBps;
    // Reports
    uint64 fundingLimitHour;
    uint64 fundingLimitDay;
    uint64 fundingLimitMonth;
    uint128 positionTolerance;
    /// @dev Largest fair difference between a price at Lighter and Chainlink.
    uint16 fillPriceToleranceBps;
    /// @dev Margin of the books at or below which a liquidation is believable.
    uint16 liquidationMarginBps;
    // Prices
    uint32 maxPriceAge;
    uint16 twapToleranceBps;
    uint16 swapToleranceBps;
    /// @dev Worst price of an order sent by the contract, above the Chainlink price. Its fills may
    /// differ as much.
    uint16 contractOrderToleranceBps;
    // Rise of the price above the one at 2x
    uint16 adjustRiseBps;
    uint16 guardRiseBps;
    uint16 emergencyRiseBps;
    // Money, in USDG
    /// @dev First deposit. Its shares stay locked.
    uint64 seedDeposit;
    /// @dev Part of the seed that creates the Lighter account. The rest pays for the first asset.
    uint64 seedCollateral;
    uint64 minDeposit;
    /// @dev USDG for 1e18 Yield when the pool is created.
    uint64 yieldPoolStartPrice;
}
