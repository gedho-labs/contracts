// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Test} from "forge-std/Test.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {
    IUniswapV3Factory,
    IUniswapV3Periphery,
    IUniswapV3Pool
} from "../../src/interfaces/IUniswapV3.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";

/// @notice Checks the addresses of markets/ETH.json against the live chain.
contract EthMarketForkTest is Test {
    MarketTerms internal terms;

    function setUp() public {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        terms = MarketFile.read("markets/ETH.json");
    }

    function test_marketOfTheFile() public {
        GedhoMarket market = new GedhoMarket(terms, RobinhoodChain.USDG);
        assertEq(abi.encode(market.terms()), abi.encode(terms));
    }

    function test_asset() public view {
        assertEq(IERC20Metadata(terms.asset).decimals(), 18, "decimals");
        assertEq(IERC20Metadata(terms.asset).symbol(), "WETH", "symbol");
        assertEq(
            IUniswapV3Periphery(RobinhoodChain.UNISWAP_V3_SWAP_ROUTER).WETH9(), terms.asset, "WETH9"
        );
        assertEq(
            IUniswapV3Periphery(RobinhoodChain.UNISWAP_V3_POSITION_MANAGER).WETH9(),
            terms.asset,
            "WETH9"
        );
    }

    function test_priceFeed() public view {
        IAggregatorV3 feed = IAggregatorV3(terms.priceFeed);
        assertEq(feed.decimals(), RobinhoodChain.CHAINLINK_DECIMALS, "decimals");
        assertEq(feed.description(), "ETH / USD", "description");

        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertGt(answer, 100e8, "price below 100 USD");
        assertLt(answer, 100_000e8, "price above 100,000 USD");
        assertLe(updatedAt, vm.getBlockTimestamp(), "price from the future");
        assertLe(vm.getBlockTimestamp() - updatedAt, terms.maxPriceAge, "stale price");
    }

    function test_priceFeedKeepsEarlierRounds() public view {
        IAggregatorV3 feed = IAggregatorV3(terms.priceFeed);
        (uint80 latest,,, uint256 latestAt,) = feed.latestRoundData();
        (uint80 id, int256 answer,, uint256 updatedAt,) = feed.getRoundData(latest - 1);
        assertEq(id, latest - 1, "round");
        assertGt(answer, 0, "price");
        assertLe(updatedAt, latestAt, "order");
        assertEq(feed.phaseId(), latest >> 64, "phase");
    }

    function test_pool() public view {
        uint24 fee = IUniswapV3Pool(terms.pool).fee();
        assertEq(fee, 100);
        assertEq(
            IUniswapV3Factory(RobinhoodChain.UNISWAP_V3_FACTORY)
                .getPool(terms.asset, RobinhoodChain.USDG, fee),
            terms.pool
        );
    }
}
