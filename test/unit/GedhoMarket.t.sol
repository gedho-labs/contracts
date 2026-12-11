// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice A price feed with other decimals.
contract FeedWithDecimals {
    uint8 public decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }
}

/// @notice Terms that would break a vault are refused, and those just inside the limits are not. Starts
/// from the terms of ETH.
contract GedhoMarketTest is MarketSetup {
    uint256 internal constant NOW = 1_796_000_400;

    function setUp() public {
        vm.warp(NOW);
        _prepareTerms(new MockToken("USDG", 6), 1600e8);
    }

    function _accepts() private {
        _newMarket();
    }

    function _refuses(bytes4 reason) private {
        vm.expectRevert(reason);
        _newMarket();
    }

    // ---------------------------------------------------------------- label

    function test_goodLabels() public {
        string[5] memory good = ["A", "BTC", "1000PEPE", "ABCDEFGH", "Z09"];
        for (uint256 i; i < good.length; ++i) {
            terms.label = good[i];
            assertEq(_newMarket().label(), good[i]);
        }
    }

    function test_badLabels() public {
        string[8] memory bad = ["", "ABCDEFGHI", "btc", "BT C", "BTC-1", "@", "[", "BTC\x00"];
        for (uint256 i; i < bad.length; ++i) {
            terms.label = bad[i];
            _refuses(IGedhoMarket.BadLabel.selector);
        }
        terms.label = "/";
        _refuses(IGedhoMarket.BadLabel.selector);
        terms.label = ":";
        _refuses(IGedhoMarket.BadLabel.selector);
        terms.label = unicode"É";
        _refuses(IGedhoMarket.BadLabel.selector);
    }

    // ---------------------------------------------------------------- addresses and decimals

    function _setDecimals(uint8 decimals) private {
        asset = new MockToken("ASSET", decimals);
        pool = new MockPool(address(asset), address(usdg), POOL_FEE, 1600e8, 1e18);
        terms.asset = address(asset);
        terms.pool = address(pool);
        terms.positionTolerance = uint128(50 * 10 ** (decimals - terms.lighterSizeDecimals));
    }

    function test_decimalsOfTheAsset() public {
        for (uint8 decimals = 8; decimals <= 18; ++decimals) {
            _setDecimals(decimals);
            GedhoMarket market = _newMarket();
            assertEq(market.valueScale(), 10 ** (uint256(decimals) + 2));
            assertEq(market.shortLot(), 10 ** (uint256(decimals) - 4));
            // One unit at 1,600 USD.
            assertEq(10 ** uint256(decimals) * 1600e8 / market.valueScale(), 1600e6);
        }
        _setDecimals(7);
        _refuses(IGedhoMarket.BadDecimals.selector);
        _setDecimals(19);
        _refuses(IGedhoMarket.BadDecimals.selector);
    }

    function _bitcoinTerms() private {
        _setDecimals(8);
        terms.lighterSizeDecimals = 5;
        terms.lighterPriceDecimals = 1;
        terms.positionTolerance = 50_000;
        terms.seedDeposit = 100e6;
        terms.seedCollateral = 30e6;
        terms.minDeposit = 100e6;
        feed.push(100_000e8);
    }

    function test_eightDecimalsAtHundredThousand() public {
        _bitcoinTerms();
        GedhoMarket market = _newMarket();
        assertEq(1e8 * uint256(100_000e8) / market.valueScale(), 100_000e6);
        assertEq(market.shortLot(), 1e3);
    }

    function test_decimalsOfUsdg() public {
        uint8[2] memory bad = [uint8(5), 7];
        for (uint256 i; i < bad.length; ++i) {
            _prepareTerms(new MockToken("USDG", bad[i]), 1600e8);
            _refuses(IGedhoMarket.BadDecimals.selector);
        }
    }

    function test_decimalsOfTheFeed() public {
        uint8[3] memory bad = [uint8(7), 9, 18];
        for (uint256 i; i < bad.length; ++i) {
            terms.priceFeed = address(new FeedWithDecimals(bad[i]));
            _refuses(IGedhoMarket.BadDecimals.selector);
        }
    }

    function test_decimalsOfLighter() public {
        terms.lighterPriceDecimals = 9;
        _refuses(IGedhoMarket.BadDecimals.selector);
        terms.lighterPriceDecimals = 8;
        terms.positionTolerance = 10e18;
        feed.push(0.4e8);
        _accepts();
        _prepareTerms(usdg, 1600e8);

        _setDecimals(8);
        terms.lighterSizeDecimals = 9;
        _refuses(IGedhoMarket.BadDecimals.selector);
        terms.lighterSizeDecimals = 8;
        terms.positionTolerance = 10;
        assertEq(_newMarket().shortLot(), 1);
    }

    /// @dev The call itself fails, so there is no reason.
    function _refusesWithoutReason() private {
        try this.newMarket() {
            fail("accepted");
        } catch (bytes memory reason) {
            assertEq(reason.length, 0);
        }
    }

    function newMarket() external {
        _newMarket();
    }

    function test_assetWithoutCode() public {
        terms.asset = makeAddr("nothing");
        terms.pool = address(new MockPool(terms.asset, address(usdg), POOL_FEE, 1600e8, 1e18));
        _refusesWithoutReason();
    }

    function test_feedWithoutCode() public {
        terms.priceFeed = makeAddr("nothing");
        _refusesWithoutReason();
    }

    function test_poolWithoutCode() public {
        terms.pool = makeAddr("nothing");
        _refusesWithoutReason();
    }

    /// @dev USDG before and after the asset in the pool.
    function test_bothOrdersOfThePool() public {
        address[2] memory places = [address(0x1001), address(type(uint160).max - 1)];
        for (uint256 i; i < 2; ++i) {
            deployCodeTo("MockToken.sol:MockToken", abi.encode("USDG", uint8(6)), places[i]);
            _prepareTerms(MockToken(places[i]), 1600e8);
            assertEq(pool.token0() == address(usdg), i == 0);
            _accepts();
        }
    }

    function test_poolOfOtherTokens() public {
        address other = address(new MockToken("OTHER", 18));
        terms.pool = address(new MockPool(other, address(usdg), POOL_FEE, 1600e8, 1e18));
        _refuses(IGedhoMarket.BadAddress.selector);
        terms.pool = address(new MockPool(address(asset), other, POOL_FEE, 1600e8, 1e18));
        _refuses(IGedhoMarket.BadAddress.selector);
        terms.pool = address(pool);
        terms.asset = address(usdg);
        _refuses(IGedhoMarket.BadAddress.selector);
    }

    /// @dev On each side of the pool the right token is beside a wrong one.
    function test_poolWithOneRightToken() public {
        address[2] memory others = [address(0x1001), address(type(uint160).max - 1)];
        for (uint256 i; i < 2; ++i) {
            deployCodeTo("MockToken.sol:MockToken", abi.encode("OTHER", uint8(18)), others[i]);
            terms.pool = address(new MockPool(others[i], address(usdg), POOL_FEE, 1600e8, 1e18));
            _refuses(IGedhoMarket.BadAddress.selector);
            terms.pool = address(new MockPool(address(asset), others[i], POOL_FEE, 1600e8, 1e18));
            _refuses(IGedhoMarket.BadAddress.selector);
        }
    }

    // ---------------------------------------------------------------- rises

    function _setRises(uint16 margin, uint16 a, uint16 g, uint16 e) private {
        terms.maintenanceMarginBps = margin;
        terms.liquidationMarginBps = margin + 380;
        terms.adjustRiseBps = a;
        terms.guardRiseBps = g;
        terms.emergencyRiseBps = e;
    }

    function test_risesOfEthNeedASmallMargin() public {
        _setRises(120, 2400, 3600, 4800);
        _accepts();
        _setRises(500, 2400, 3600, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(500, 2000, 3100, 4200);
        _accepts();
    }

    /// @dev Margins at which the liquidation comes after a round number.
    function test_limitsOfTheRises() public {
        // 25%: liquidation at 20%, half 10%, three quarters 15%.
        _setRises(2500, 1000, 1500, 1999);
        _refuses(IGedhoMarket.BadRises.selector); // step below 5%
        _setRises(2500, 900, 1400, 1999);
        _accepts();
        _setRises(2500, 1000, 1500, 2000);
        _refuses(IGedhoMarket.BadRises.selector); // at the liquidation
        _setRises(2500, 900, 1400, 2000);
        _refuses(IGedhoMarket.BadRises.selector);
        // 20%: liquidation at 25%, half 12.5%, three quarters 18.75%.
        _setRises(2000, 1250, 1875, 2400);
        _accepts();
        _setRises(2000, 1251, 1875, 2400);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(2000, 1250, 1876, 2400);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(2000, 1250, 1875, 2499);
        _accepts();
        _setRises(2000, 1250, 1875, 2500);
        _refuses(IGedhoMarket.BadRises.selector);
    }

    function test_risesAreInOrderAndApart() public {
        _setRises(120, 2400, 2400, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 2400, 2899, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 2400, 2900, 4800);
        _accepts();
        _setRises(120, 2400, 2900, 3399);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 2400, 2900, 3400);
        _accepts();
        _setRises(120, 3600, 2400, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 2400, 4800, 3600);
        _refuses(IGedhoMarket.BadRises.selector);
    }

    function test_smallestAdjustment() public {
        _setRises(120, 500, 3600, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 501, 3600, 4800);
        _accepts();
        // Percent in place of basis points.
        _setRises(120, 24, 36, 48);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(120, 0, 3600, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
    }

    function test_marginsThatLeaveNoRoom() public {
        _setRises(0, 2400, 3600, 4800);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(4999, 501, 1001, 1501);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(5000, 501, 1001, 1501);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(5001, 501, 1001, 1501);
        _refuses(IGedhoMarket.BadRises.selector);
        _setRises(3042, 501, 1001, 1501);
        _accepts();
        _setRises(3043, 501, 1001, 1501);
        _refuses(IGedhoMarket.BadRises.selector);
    }

    /// @dev With the highest guard, the books are still above any margin at which a liquidation is
    /// believed, so no check compares the two.
    function testFuzz_guardComesBeforeABelievedLiquidation(uint16 margin, uint16 guard) public {
        margin = uint16(bound(margin, 1, 3042));
        uint256 highest = 3 * 10_000 * (5000 - uint256(margin)) / (4 * (10_000 + uint256(margin)));
        guard = uint16(bound(guard, 1001, highest));
        uint256 emergency = (10_000 * (5000 - uint256(margin)) - 1) / (10_000 + uint256(margin));
        if (emergency < guard + 500) guard = uint16(emergency - 500);
        _setRises(margin, 501, guard, uint16(emergency));
        _accepts();
        uint256 atGuard = (5000 - uint256(guard)) * 10_000 / (10_000 + uint256(guard));
        assertGt(atGuard, terms.liquidationMarginBps);
    }

    // ---------------------------------------------------------------- liquidation

    function _setLiquidation(uint16 margin, uint16 tolerance, uint16 believed) private {
        _setRises(margin, 2000, 3100, 4200);
        terms.fillPriceToleranceBps = tolerance;
        terms.liquidationMarginBps = believed;
    }

    function test_liquidationMargin() public {
        _setLiquidation(500, 100, 605);
        _accepts();
        _setLiquidation(500, 100, 604);
        _refuses(IGedhoMarket.BadLiquidationMargin.selector);
        _setLiquidation(500, 100, 880);
        _accepts();
        _setLiquidation(500, 100, 881);
        _refuses(IGedhoMarket.BadLiquidationMargin.selector);
        _setLiquidation(500, 100, 499);
        _refuses(IGedhoMarket.BadLiquidationMargin.selector);
    }

    /// @dev Prices that differ too much leave no margin for the liquidation.
    function test_liquidationMarginOfARoughMarket() public {
        _setLiquidation(500, 361, 880);
        _accepts();
        _setLiquidation(500, 362, 880);
        _refuses(IGedhoMarket.BadLiquidationMargin.selector);
    }

    // ---------------------------------------------------------------- funding

    function _setFunding(uint64 hour, uint64 day, uint64 month) private {
        terms.fundingLimitHour = hour;
        terms.fundingLimitDay = day;
        terms.fundingLimitMonth = month;
    }

    function test_fundingLimits() public {
        _setFunding(0.00026e18, 0.00624e18, 0.1872e18);
        _accepts();
        _setFunding(0.00026e18 + 1, 0.006e18, 0.1e18);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(0.00026e18, 0.00624e18 + 1, 0.1872e18);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(0.00026e18, 0.00624e18, 0.1872e18 + 1);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(0, 0, 0);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(0.0001e18, 0, 0);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(0.0001e18, 0.0006e18, 0);
        _refuses(IGedhoMarket.BadFundingLimit.selector);
        _setFunding(1, 1, 1);
        _accepts();
    }

    /// @dev What a wrong rate could book while Admin lifted the other limits.
    function test_mostFundingWithoutTheOtherLimits() public pure {
        uint256 hoursLifted = (P.MAX_FUNDING_ALLOWANCE + 1 days) / 1 hours;
        assertEq(hoursLifted, 192);
        assertLe(hoursLifted * P.MAX_FUNDING_LIMIT_HOUR, 0.05e18);
    }

    // ---------------------------------------------------------------- tolerances

    function test_limitsOfTheTolerances() public {
        terms.fillPriceToleranceBps = 0;
        _refuses(IGedhoMarket.BadTolerance.selector);
        terms.fillPriceToleranceBps = 1;
        _accepts();

        terms.contractOrderToleranceBps = 0;
        _refuses(IGedhoMarket.BadTolerance.selector);
        terms.contractOrderToleranceBps = 2000;
        _accepts();
        terms.contractOrderToleranceBps = 2001;
        _refuses(IGedhoMarket.BadTolerance.selector);
        terms.contractOrderToleranceBps = 500;

        terms.twapToleranceBps = 0;
        _refuses(IGedhoMarket.BadTolerance.selector);
        terms.twapToleranceBps = 1;
        _accepts();

        terms.swapToleranceBps = 2000;
        terms.seedCollateral = 4e6;
        _accepts();
        terms.swapToleranceBps = 2001;
        _refuses(IGedhoMarket.BadTolerance.selector);
    }

    function test_priceAge() public {
        terms.maxPriceAge = 0;
        _refuses(IGedhoMarket.BadTolerance.selector);
        terms.maxPriceAge = 2 days;
        _accepts();
        terms.maxPriceAge = 2 days + 1;
        _refuses(IGedhoMarket.BadTolerance.selector);
        // Milliseconds in place of seconds.
        terms.maxPriceAge = 90_000_000;
        _refuses(IGedhoMarket.BadTolerance.selector);
    }

    /// @dev The pool may be 1% above Chainlink, measured from the pool, and takes its fee.
    function test_swapTolerance() public {
        terms.swapToleranceBps = 103;
        _accepts();
        terms.swapToleranceBps = 102;
        _refuses(IGedhoMarket.BadTolerance.selector);
        // A dear pool, 1%.
        terms.pool = address(new MockPool(address(asset), address(usdg), 10_000, 1600e8, 1e18));
        terms.swapToleranceBps = 204;
        _accepts();
        terms.swapToleranceBps = 203;
        _refuses(IGedhoMarket.BadTolerance.selector);
    }

    function test_poolNeedsHistory() public {
        pool = new MockPool(address(asset), address(usdg), POOL_FEE, 1600e8, 1e18);
        terms.pool = address(pool);
        // The first observation is an hour old when the pool is created.
        vm.warp(NOW - 50 minutes);
        _accepts();
        vm.warp(NOW - 50 minutes - 1);
        vm.expectRevert(bytes("OLD"));
        _newMarket();
    }

    /// @dev A quiet pool answers from its only observation, and no longer after the next swap. Places that
    /// were only asked for do not count.
    function test_poolNeedsManyObservations() public {
        pool.setCardinality(601);
        _accepts();
        pool.setCardinality(600);
        _refuses(IGedhoMarket.BadTolerance.selector);
        pool.setCardinality(1);
        _refuses(IGedhoMarket.BadTolerance.selector);
    }

    function test_positionTolerance() public {
        terms.positionTolerance = 10 * 0.0001e18;
        _accepts();
        terms.positionTolerance = 10 * 0.0001e18 - 1;
        _refuses(IGedhoMarket.BadTolerance.selector);
        // The smallest deposit, 50 USD.
        terms.positionTolerance = 0.03125e18;
        _accepts();
        terms.positionTolerance = 0.03125e18 + 1;
        _refuses(IGedhoMarket.BadTolerance.selector);
    }

    // ---------------------------------------------------------------- amounts

    function test_seedPaysForItsAsset() public {
        // Two thirds at 1.5% above: 13.533333...
        terms.seedCollateral = 6_466_666;
        _accepts();
        terms.seedCollateral = 6_466_667;
        _refuses(IGedhoMarket.BadAmount.selector);
        terms.seedCollateral = 20e6;
        _refuses(IGedhoMarket.BadAmount.selector);
        terms.seedCollateral = 21e6;
        _refuses(IGedhoMarket.BadAmount.selector);
        terms.seedCollateral = 1e6;
        _accepts();
        terms.seedCollateral = 1e6 - 1;
        _refuses(IGedhoMarket.BadAmount.selector);
    }

    /// @dev Two thirds of 30 USD at 1.5% above are exactly 20.30 USD.
    function test_seedPaysExactlyForItsAsset() public {
        terms.seedDeposit = 30e6;
        terms.seedCollateral = 9.7e6;
        _accepts();
        terms.seedCollateral = 9.7e6 + 1;
        _refuses(IGedhoMarket.BadAmount.selector);
    }

    /// @dev After the seed there is room for the smallest deposit. Here the vault can hold 140.73 USD.
    function test_seedFitsLighter() public {
        terms.lighterPriceDecimals = 8;
        terms.positionTolerance = 10e18;
        feed.push(0.4e8);
        terms.seedDeposit = 90_737_488;
        assertEq(_newMarket().maxValue(), 90_737_488 + 50e6);
        terms.seedDeposit += 1;
        _refuses(IGedhoMarket.BadAmount.selector);
    }

    function test_amountsThatAreZero() public {
        terms.minDeposit = 0;
        _refuses(IGedhoMarket.LotTooLarge.selector);
        terms.minDeposit = 50e6;
        terms.yieldPoolStartPrice = 0;
        _refuses(IGedhoMarket.BadAmount.selector);
        terms.yieldPoolStartPrice = 1;
        _accepts();
    }

    // ---------------------------------------------------------------- price now

    function test_priceIsNeeded() public {
        feed.push(0);
        _refuses(IGedhoMarket.BadPrice.selector);
        feed.push(-1);
        _refuses(IGedhoMarket.BadPrice.selector);
        feed.setBroken(true);
        vm.expectRevert(bytes("broken"));
        _newMarket();
    }

    function test_priceIsFresh() public {
        vm.warp(NOW + 25 hours);
        _accepts();
        vm.warp(NOW + 25 hours + 1);
        _refuses(IGedhoMarket.BadPrice.selector);
    }

    /// @dev Prices at Lighter are a number of 32 bits, with room for a rise to a hundred times the price.
    function test_priceFitsLighter() public {
        terms.lighterPriceDecimals = 6;
        feed.push(42.949672e8);
        _accepts();
        feed.push(42.949673e8);
        _refuses(IGedhoMarket.BadPrice.selector);
    }

    /// @dev Size times price has 48 bits at Lighter, here 8 decimals, also at twice the price.
    function test_largestValueFitsLighter() public {
        terms.lighterPriceDecimals = 4;
        terms.positionTolerance = 1e18;
        feed.push(40e8);
        assertEq(terms.lighterSizeDecimals + terms.lighterPriceDecimals, 8);
        assertEq(_newMarket().maxValue(), 1_407_374_883_553); // 2^48 - 1 over 200
    }

    function test_bitcoinPrice() public {
        _bitcoinTerms();
        _accepts();
        terms.lighterPriceDecimals = 4;
        _refuses(IGedhoMarket.BadPrice.selector);
    }

    function test_priceHasManySteps() public {
        terms.positionTolerance = 1e18;
        feed.push(10e8);
        _accepts();
        feed.push(10e8 - 1);
        _refuses(IGedhoMarket.BadPrice.selector);
    }

    /// @dev One lot is at most 5% of the short of the seed, and 50 fit into the short of the smallest
    /// deposit. For ETH both end at 6,666.67 USD.
    function test_lotOfEth() public {
        terms.positionTolerance = 0.001e18;
        feed.push(6666.66666666e8);
        _accepts();
        feed.push(6666.66666667e8);
        _refuses(IGedhoMarket.LotTooLarge.selector);
    }

    /// @dev A lot of 0.80 USD is exactly 5% of 16 USD, and 50 of them are 40 USD.
    function test_lotAtTheLimit() public {
        feed.push(8000e8);
        terms.positionTolerance = 0.001e18;
        terms.seedDeposit = 24e6;
        terms.minDeposit = 60e6;
        _accepts();
        terms.seedDeposit = 24e6 - 1;
        _refuses(IGedhoMarket.LotTooLarge.selector);
        terms.seedDeposit = 24e6;
        terms.minDeposit = 60e6 - 1;
        _refuses(IGedhoMarket.LotTooLarge.selector);
    }

    function test_lotForTheSeed() public {
        terms.positionTolerance = 0.001e18;
        terms.minDeposit = 1000e6;
        feed.push(6666.66666667e8);
        _refuses(IGedhoMarket.LotTooLarge.selector);
    }

    function test_lotForTheSmallestDeposit() public {
        terms.positionTolerance = 0.001e18;
        terms.seedDeposit = 3000e6;
        feed.push(6666.66666667e8);
        _refuses(IGedhoMarket.LotTooLarge.selector);
        // A lot of 100 USD.
        terms.lighterSizeDecimals = 0;
        terms.positionTolerance = 10e18;
        feed.push(100e8);
        _refuses(IGedhoMarket.LotTooLarge.selector);
    }
}
