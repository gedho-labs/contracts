// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice The numbers of the BTC market, written out so that a changed file is noticed.
contract BtcMarketTest is Test {
    uint256 internal constant PRICE = 47_400e8;

    MarketTerms internal terms;
    GedhoMarket internal market;

    function setUp() public {
        vm.warp(1_796_000_400);
        MockToken usdg = new MockToken("USDG", 6);
        terms = MarketFile.read("markets/BTC.json");
        MockToken asset = new MockToken("cbBTC", 8);
        MockOracle feed = new MockOracle(int256(PRICE));
        MockPool pool = new MockPool(address(asset), address(usdg), 500, PRICE, 1e18);
        terms.asset = address(asset);
        terms.priceFeed = address(feed);
        terms.pool = address(pool);
        market = new GedhoMarket(terms, address(usdg));
    }

    function test_names() public view {
        assertEq(market.label(), "BTC");
    }

    function test_addressesOfTheFile() public view {
        MarketTerms memory t = MarketFile.read("markets/BTC.json");
        assertEq(t.asset, 0xCEC185eB182c47d1bA1EFc84e6959e18cd620Be4);
        assertEq(t.priceFeed, 0x0009cD492adf8167f9eEBf1293556A673530a21a);
        assertEq(t.pool, 0x9664D869540E9D0a76f12C6623946C6D5d201e09);
    }

    function test_units() public view {
        assertEq(market.valueScale(), 1e10);
        assertEq(market.shortLot(), 1000);
        assertEq(
            1e8 * PRICE / market.valueScale(), 47_400 * 10 ** uint256(RobinhoodChain.USDG_DECIMALS)
        );
    }

    function test_lighter() public view {
        assertEq(terms.lighterMarket, 1);
        assertEq(terms.lighterSizeDecimals, 5);
        assertEq(terms.lighterPriceDecimals, 1);
        assertEq(terms.maintenanceMarginBps, 120);
    }

    function test_limits() public view {
        assertEq(terms.fundingLimitHour, 0.00015e18);
        assertEq(terms.fundingLimitDay, 0.0006e18);
        assertEq(terms.fundingLimitMonth, 0.012e18);
        assertEq(terms.fillPriceToleranceBps, 100);
        assertEq(terms.liquidationMarginBps, 500);
        assertEq(terms.maxPriceAge, 25 hours);
        assertEq(terms.twapToleranceBps, 100);
        assertEq(terms.swapToleranceBps, 150);
        assertEq(terms.contractOrderToleranceBps, 500);
        assertEq(terms.adjustRiseBps, 2400);
        assertEq(terms.guardRiseBps, 3600);
        assertEq(terms.emergencyRiseBps, 4800);
    }

    function test_money() public view {
        assertEq(terms.seedDeposit, 20e6);
        assertEq(terms.seedCollateral, 6e6);
        assertEq(terms.minDeposit, 40e6);
        assertEq(terms.yieldPoolStartPrice, 0.004e6);
    }

    function test_positionToleranceIsTheSmallestLighterOrder() public view {
        // Lighter's smallest BTC order is 0.0002 BTC.
        assertEq(terms.positionTolerance, 0.0002e8);
        assertEq(terms.positionTolerance, 20 * market.shortLot());
    }

    function test_maxValue() public view {
        assertEq(market.maxValue(), 140_737_488.355327e6);
    }
}
