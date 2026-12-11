// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {RobinhoodChain} from "../config/RobinhoodChain.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {MarketTerms} from "../types/MarketTerms.sol";

/// @notice Checks the terms of one market once and keeps them.
contract GedhoMarket is IGedhoMarket {
    uint256 private constant ONE = 10_000;
    /// @dev Fees of a pool are in hundredths of a basis point.
    uint256 private constant FEE_UNIT = 1e6;

    MarketTerms private _terms;
    address public immutable override usdg;
    uint256 public immutable override valueScale;
    uint256 public immutable override shortLot;
    uint256 public immutable override maxValue;

    constructor(MarketTerms memory t, address usdg_) {
        _checkLabel(bytes(t.label));
        uint256 decimals = _checkAddresses(t, usdg_);
        usdg = usdg_;
        valueScale =
            10 ** (decimals + RobinhoodChain.CHAINLINK_DECIMALS - RobinhoodChain.USDG_DECIMALS);
        shortLot = 10 ** (decimals - t.lighterSizeDecimals);
        // Lighter keeps a size times a price in 48 bits.
        maxValue = uint256(type(uint48).max) * 10 ** uint256(RobinhoodChain.USDG_DECIMALS)
            / (P.OLD_PRICE_MULTIPLE
                * 10
                ** (uint256(t.lighterSizeDecimals) + t.lighterPriceDecimals));

        _checkRises(t);
        _checkLiquidationMargin(t);
        _checkFundingLimits(t);
        _checkTolerances(t);
        _checkAmounts(t);
        _checkAtPrice(t);
        _terms = t;
    }

    function terms() external view override returns (MarketTerms memory) {
        return _terms;
    }

    function label() external view override returns (string memory) {
        return _terms.label;
    }

    // ---------------------------------------------------------------- checks

    function _checkLabel(bytes memory text) private pure {
        if (text.length == 0 || text.length > P.MAX_LABEL_LENGTH) revert BadLabel();
        for (uint256 i; i < text.length; ++i) {
            bytes1 c = text[i];
            bool letter = c >= "A" && c <= "Z";
            bool digit = c >= "0" && c <= "9";
            if (!letter && !digit) revert BadLabel();
        }
    }

    /// @return decimals Of the asset.
    function _checkAddresses(MarketTerms memory t, address usdg_)
        private
        view
        returns (uint256 decimals)
    {
        if (!_isPair(IUniswapV3Pool(t.pool), t.asset, usdg_)) revert BadAddress();

        decimals = IERC20Metadata(t.asset).decimals();
        if (decimals < P.MIN_ASSET_DECIMALS || decimals > P.MAX_ASSET_DECIMALS) {
            revert BadDecimals();
        }
        uint256 feedDecimals = IAggregatorV3(t.priceFeed).decimals();
        if (feedDecimals != RobinhoodChain.CHAINLINK_DECIMALS) revert BadDecimals();
        uint256 usdgDecimals = IERC20Metadata(usdg_).decimals();
        if (usdgDecimals != RobinhoodChain.USDG_DECIMALS) revert BadDecimals();
        if (t.lighterSizeDecimals > decimals) revert BadDecimals();
        if (t.lighterPriceDecimals > feedDecimals) revert BadDecimals();
    }

    function _isPair(IUniswapV3Pool pool, address asset, address other)
        private
        view
        returns (bool)
    {
        (address token0, address token1) = (pool.token0(), pool.token1());
        if (token0 == asset) return token1 == other;
        return token0 == other && token1 == asset;
    }

    /// @dev Half of the way to the liquidation for an adjustment, three quarters for a guard.
    function _checkRises(MarketTerms memory t) private pure {
        uint256 m = t.maintenanceMarginBps;
        (uint256 a, uint256 g, uint256 e) = (t.adjustRiseBps, t.guardRiseBps, t.emergencyRiseBps);
        uint256 step = P.SERIES_OPEN_TOLERANCE_BPS;
        // A series opens up to a step away from 2x, so nothing may be due there.
        if (m == 0 || a <= step || g < a + step || e < g + step) revert BadRises();
        if (m >= P.TARGET_MARGIN_BPS) revert BadRises();

        // Rise at which the liquidation comes, times (ONE + m).
        uint256 room = ONE * (P.TARGET_MARGIN_BPS - m);
        if (2 * a * (ONE + m) > room) revert BadRises();
        if (4 * g * (ONE + m) > 3 * room) revert BadRises();
        if (e * (ONE + m) >= room) revert BadRises();
    }

    /// @dev Lighter liquidates at its own price. The books see that moment at Chainlink.
    function _checkLiquidationMargin(MarketTerms memory t) private pure {
        uint256 m = t.maintenanceMarginBps;
        uint256 most = t.liquidationMarginBps;
        if (most < m || most > m + P.MAX_LIQUIDATION_MARGIN_GAP_BPS) revert BadLiquidationMargin();
        if ((most - m) * ONE < (ONE + m) * t.fillPriceToleranceBps) revert BadLiquidationMargin();
    }

    function _checkFundingLimits(MarketTerms memory t) private pure {
        (uint256 hour, uint256 day) = (t.fundingLimitHour, t.fundingLimitDay);
        uint256 month = t.fundingLimitMonth;
        if (hour > P.MAX_FUNDING_LIMIT_HOUR) revert BadFundingLimit();
        if (day > hour * P.FUNDING_WINDOW_DAY) revert BadFundingLimit();
        uint256 daysOfMonth = P.FUNDING_WINDOW_MONTH / P.FUNDING_WINDOW_DAY;
        if (month == 0 || month > day * daysOfMonth) revert BadFundingLimit();
    }

    function _checkTolerances(MarketTerms memory t) private view {
        if (t.maxPriceAge == 0 || t.maxPriceAge > P.MAX_PRICE_AGE) revert BadTolerance();
        if (!_isTolerance(t.fillPriceToleranceBps)) revert BadTolerance();
        if (!_isTolerance(t.contractOrderToleranceBps)) revert BadTolerance();
        if (!_isTolerance(t.twapToleranceBps)) revert BadTolerance();
        if (!_isTolerance(t.swapToleranceBps)) revert BadTolerance();
        if (t.positionTolerance < P.MIN_POSITION_TOLERANCE_LOTS * shortLot) revert BadTolerance();

        // A price that counts as good must also be good enough to buy at, which is harder than to sell.
        IUniswapV3Pool pool = IUniswapV3Pool(t.pool);
        uint256 worst = (ONE + t.swapToleranceBps) * (ONE - t.twapToleranceBps);
        if (worst * (FEE_UNIT - pool.fee()) < ONE * ONE * FEE_UNIT) revert BadTolerance();
        // The pool writes at most one observation in a second, so these always cover the average.
        (,,, uint16 observations,,,) = pool.slot0();
        if (observations <= P.TWAP_WINDOW) revert BadTolerance();
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = P.TWAP_WINDOW;
        pool.observe(secondsAgos);
    }

    function _isTolerance(uint256 bps) private pure returns (bool) {
        return bps != 0 && bps <= P.MAX_TOLERANCE_BPS;
    }

    function _checkAmounts(MarketTerms memory t) private view {
        (uint256 seed, uint256 collateral) = (t.seedDeposit, t.seedCollateral);
        if (collateral < P.LIGHTER_MIN_DEPOSIT || collateral >= seed) revert BadAmount();
        // Two thirds of the seed become the asset, at the worst price.
        if ((seed - collateral) * 3 * ONE < 2 * seed * (ONE + t.swapToleranceBps)) {
            revert BadAmount();
        }
        // Room for the first deposit after the seed.
        if (seed + t.minDeposit > maxValue) revert BadAmount();
        if (t.yieldPoolStartPrice == 0) revert BadAmount();
    }

    /// @dev The price can rise later. Then readyForSeries() and the rounds wait for larger deposits.
    function _checkAtPrice(MarketTerms memory t) private view {
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(t.priceFeed).latestRoundData();
        if (answer < 0 || block.timestamp > updatedAt + t.maxPriceAge) revert BadPrice();
        uint256 price = uint256(answer);

        // Lighter keeps a price in 32 bits.
        uint256 step = 10 ** (RobinhoodChain.CHAINLINK_DECIMALS - t.lighterPriceDecimals);
        uint256 steps = price / step;
        if (steps < P.MIN_PRICE_STEPS) revert BadPrice();
        if (steps * P.PRICE_HEADROOM > type(uint32).max) revert BadPrice();

        // Two thirds of a deposit become the short.
        uint256 lot = shortLot * price;
        uint256 shortOfSeed = 2 * uint256(t.seedDeposit) * valueScale;
        if (3 * lot * ONE > shortOfSeed * P.SERIES_OPEN_TOLERANCE_BPS) revert LotTooLarge();
        uint256 smallest = 2 * uint256(t.minDeposit) * valueScale;
        if (3 * lot * P.MIN_DEPOSIT_LOTS > smallest) revert LotTooLarge();
        if (t.positionTolerance * price > t.minDeposit * valueScale) revert BadTolerance();
    }
}
