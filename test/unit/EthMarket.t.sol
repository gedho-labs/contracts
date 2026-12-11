// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MarketFile} from "../../script/MarketFile.sol";
import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice The numbers of the ETH market, written out so that a changed file is noticed.
contract EthMarketTest is MarketSetup {
    GedhoMarket internal market;

    function setUp() public {
        vm.warp(1_796_000_400);
        _prepareTerms(new MockToken("USDG", 6), 1621e8);
        market = _newMarket();
    }

    function test_names() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.label, "ETH");
        assertEq(market.label(), "ETH");
    }

    function test_addressesOfTheFile() public view {
        MarketTerms memory t = MarketFile.read("markets/ETH.json");
        assertEq(t.asset, 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73);
        assertEq(t.priceFeed, 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9);
        assertEq(t.pool, 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca);
    }

    function test_addressesOfTheMarket() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.asset, address(asset));
        assertEq(t.priceFeed, address(feed));
        assertEq(t.pool, address(pool));
    }

    function test_units() public view {
        assertEq(market.valueScale(), 1e20);
        assertEq(market.shortLot(), 0.0001e18);
        uint256 price = 1621 * 10 ** RobinhoodChain.CHAINLINK_DECIMALS;
        assertEq(
            1e18 * price / market.valueScale(), 1621 * 10 ** uint256(RobinhoodChain.USDG_DECIMALS)
        );
    }

    function test_lighter() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.lighterMarket, 0);
        assertEq(t.lighterSizeDecimals, 4);
        assertEq(t.lighterPriceDecimals, 2);
        assertEq(t.maintenanceMarginBps, 120);
    }

    function test_reports() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.fundingLimitHour, 0.00015e18);
        assertEq(t.fundingLimitDay, 0.0006e18);
        assertEq(t.fundingLimitMonth, 0.012e18);
        assertEq(t.positionTolerance, 0.005e18);
        assertEq(t.fillPriceToleranceBps, 100);
        assertEq(t.liquidationMarginBps, 500);
    }

    function test_prices() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.maxPriceAge, 25 hours);
        assertEq(t.twapToleranceBps, 100);
        assertEq(t.swapToleranceBps, 150);
        assertEq(t.contractOrderToleranceBps, 500);
    }

    function test_rises() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.adjustRiseBps, 2400);
        assertEq(t.guardRiseBps, 3600);
        assertEq(t.emergencyRiseBps, 4800);
    }

    function test_money() public view {
        MarketTerms memory t = market.terms();
        assertEq(t.seedDeposit, 20e6);
        assertEq(t.seedCollateral, 6e6);
        assertEq(t.minDeposit, 50e6);
        assertEq(market.maxValue(), 140_737_488.355327e6);
        assertEq(t.yieldPoolStartPrice, 0.004e6);
    }

    /// @dev Margin ratio after the price rose by `rise`, starting from 2x, in basis points.
    function _marginAfter(uint256 rise) private pure returns (uint256) {
        return (P.TARGET_MARGIN_BPS - rise) * 10_000 / (10_000 + rise);
    }

    function test_marginAtEachTrigger() public view {
        MarketTerms memory t = market.terms();
        assertEq(_marginAfter(t.adjustRiseBps), 2096);
        assertEq(_marginAfter(t.guardRiseBps), 1029);
        assertEq(_marginAfter(t.emergencyRiseBps), 135);
    }

    function test_smallestDepositIsManyLots() public view {
        // Right after a reset two thirds of a deposit become the short. Rounding costs below 1%, at
        // any ETH price below 3,300 USD.
        uint256 short = uint256(terms.minDeposit) * 2 / 3;
        assertGe(short * market.valueScale() / 3300e8, 100 * market.shortLot());
    }

    function test_seedCanBuyItsAsset() public view {
        uint256 value = uint256(terms.seedDeposit) * 2 / 3;
        uint256 worst = value * (10_000 + uint256(terms.swapToleranceBps)) / 10_000;
        assertGe(terms.seedDeposit - terms.seedCollateral, worst);
        // Many lots, so that the first position is close to 2x at any ETH price below 13,000 USD.
        assertGe(value * market.valueScale() / 13_000e8, 10 * market.shortLot());
    }

    function test_fundingLimitsAreReached() public view {
        assertLt(terms.fundingLimitDay, terms.fundingLimitHour * P.FUNDING_WINDOW_DAY);
        assertLt(terms.fundingLimitMonth, terms.fundingLimitDay * 30);
    }
}
