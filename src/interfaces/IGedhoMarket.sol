// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MarketTerms} from "../types/MarketTerms.sol";

/// @notice What one market trades and which limits it has. It holds no money, has no permission and
/// never changes.
interface IGedhoMarket {
    /// @notice The label is not made of 1 to 8 capital letters or digits.
    error BadLabel();
    /// @notice The asset, the price feed or the pool does not fit the market.
    error BadAddress();
    /// @notice The decimals of the asset, the price feed or the Lighter market are not supported.
    error BadDecimals();
    /// @notice The maintenance margin leaves no room, or the rises are not in order, too close to each
    /// other or to the liquidation.
    error BadRises();
    /// @notice Liquidations are believed too early, or only after they are over.
    error BadLiquidationMargin();
    /// @notice A funding limit is zero, too high, or never reached before the shorter one.
    error BadFundingLimit();
    /// @notice A tolerance is zero, too high, or does not fit the others or the pool.
    error BadTolerance();
    /// @notice A deposit does not fit the others, or Lighter.
    error BadAmount();
    /// @notice There is no price now, or Lighter cannot express the prices of the market.
    error BadPrice();
    /// @notice One step of the short is too large for the seed or the smallest deposit.
    error LotTooLarge();

    /// @custom:caller view
    function terms() external view returns (MarketTerms memory);

    /// @custom:caller view
    function usdg() external view returns (address);

    /// @custom:caller view
    function label() external view returns (string memory);

    /// @notice USDG (6) = asset * price (8) / valueScale.
    /// @custom:caller view
    function valueScale() external view returns (uint256);

    /// @notice Short sizes are multiples of this. Less of the asset counts as none.
    /// @custom:caller view
    function shortLot() external view returns (uint256);

    /// @notice Largest value of the vault and its waiting deposits, USDG. Up to it, one order closes the
    /// whole short at twice the price, which is the largest order that Lighter takes.
    /// @custom:caller view
    function maxValue() external view returns (uint256);
}
