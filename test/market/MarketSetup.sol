// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MarketFile} from "../../script/MarketFile.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {ControlSetup} from "../control/ControlSetup.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice The terms of a market file with mocks at its addresses.
abstract contract MarketSetup is ControlSetup {
    uint24 internal constant POOL_FEE = 100;

    /// @dev A test market with 8 decimals and other limits in place of ETH.
    bool internal isTest8;

    MockToken internal usdg;
    MockToken internal asset;
    MockOracle internal feed;
    MockPool internal pool;
    MarketTerms internal terms;
    /// @dev One whole unit of the asset.
    uint256 internal unit;

    /// @param price USD for one unit of the asset, 8 decimals.
    function _prepareTerms(MockToken usdg_, uint256 price) internal {
        usdg = usdg_;
        terms = MarketFile.read(isTest8 ? "test/fixtures/TEST8.json" : "markets/ETH.json");
        asset = new MockToken(terms.label, isTest8 ? 8 : 18);
        unit = 10 ** asset.decimals();
        feed = new MockOracle(int256(price));
        pool = new MockPool(address(asset), address(usdg), POOL_FEE, price, 1e18);
        terms.asset = address(asset);
        terms.priceFeed = address(feed);
        terms.pool = address(pool);
    }

    function _newMarket() internal returns (GedhoMarket) {
        return new GedhoMarket(terms, address(usdg));
    }
}
