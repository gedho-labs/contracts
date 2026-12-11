// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {PoolPrice} from "../libraries/PoolPrice.sol";
import {Book} from "../types/GedhoTypes.sol";
import {VaultBase} from "./VaultBase.sol";

/// @notice The books of the vault, their value, and the funding index.
/// @dev Both contracts of the code of the vault inherit the layers up to VaultStatus. A virtual function
/// of these layers is written once, in a layer both inherit, so that both run the same code; the
/// fingerprint compares values, not code.
abstract contract VaultBooks is VaultBase {
    using BookMath for Book;
    using SafeCast for uint256;

    /// @dev 100% in basis points.
    uint256 internal constant ONE = 10_000;

    /// @dev Shares that own the books.
    function _effectiveSupply() internal view returns (uint256) {
        return totalSupply() - _state().leavingShares;
    }

    // ---------------------------------------------------------------- price

    /// @dev Checked price, zero when there is none. Does not fail when Chainlink or the pool does.
    function _goodPrice() internal view virtual returns (uint256) {
        (uint256 chainlink,) = _freshPrice();
        return _nearPool(chainlink, _poolPrice()) ? chainlink : 0;
    }

    /// @dev The checked price, or why there is none (`assetPrice()`).
    function _assetPrice() internal view returns (uint256 price) {
        uint256 updatedAt;
        (price, updatedAt) = _freshPrice();
        if (price == 0) revert PriceStale(updatedAt);
        uint256 pool = _poolPrice();
        if (!_nearPool(price, pool)) revert PriceDeviates(price, pool);
    }

    /// @dev Average price of the pool over ten minutes, zero when there is none or the pool fails.
    function _poolPrice() internal view virtual returns (uint256) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = P.TWAP_WINDOW;
        try IUniswapV3Pool(POOL).observe(ago) returns (int56[] memory ticks, uint160[] memory) {
            if (ticks.length != 2) return 0;
            int24 tick = PoolPrice.meanTick(ticks[0], ticks[1], P.TWAP_WINDOW);
            return PoolPrice.usdAt(tick, ASSET_IS_TOKEN0, VALUE_SCALE);
        } catch {
            return 0;
        }
    }

    /// @dev Last positive Chainlink price, however old. Only to show values, never to trade.
    function _lastPrice() internal view returns (uint256) {
        uint256 price = _feedPrice();
        return price != 0 ? price : _state().lastPrice;
    }

    /// @dev Chainlink without the pool, as reports are checked and applied. Fails when it is too old.
    function _reportPrice() internal view returns (uint256 price) {
        uint256 updatedAt;
        (price, updatedAt) = _freshPrice();
        if (price == 0) revert PriceStale(updatedAt);
    }

    /// @dev Chainlink when it is positive and at most `maxPriceAge` old, else zero, also when it fails.
    function _freshPrice() internal view returns (uint256 price, uint256 updatedAt) {
        try PRICE_FEED.latestRoundData() returns (
            uint80, int256 answer, uint256, uint256 updatedAt_, uint80
        ) {
            updatedAt = updatedAt_;
            if (answer > 0 && block.timestamp <= updatedAt + MAX_PRICE_AGE) {
                price = uint256(answer);
            }
        } catch {}
    }

    /// @dev Zero when Chainlink fails or has no price.
    function _feedPrice() private view returns (uint256) {
        try PRICE_FEED.latestRoundData() returns (uint80, int256 answer, uint256, uint256, uint80) {
            return answer > 0 ? uint256(answer) : 0;
        } catch {
            return 0;
        }
    }

    /// @dev Chainlink differs at most `twapToleranceBps` from the average of the pool. False without
    /// either price.
    function _nearPool(uint256 chainlink, uint256 pool) private view returns (bool) {
        if (chainlink == 0 || pool == 0) return false;
        uint256 difference = chainlink > pool ? chainlink - pool : pool - chainlink;
        return difference * ONE <= pool * TWAP_TOLERANCE_BPS;
    }

    // ---------------------------------------------------------------- changes

    /// @dev Cost of a finished command. The value of the vault already fell by it, so it only lowers the
    /// index, and the box pays the capital for it.
    function _chargeCost(uint256 commandId, int256 cost) internal {
        if (cost <= 0) return;
        _state()
        .fundingIndex -= Math.mulDiv(
                uint256(cost), P.SHARE_PRICE_SCALE, _effectiveSupply(), Math.Rounding.Ceil
            )
            .toInt256();
        uint256 fromBox = _state().vault.payCost(uint256(cost));
        emit CostCharged(commandId, uint256(cost), fromBox);
        _recordBook();
    }

    /// @dev After every change of the book of the vault.
    function _recordBook() internal {
        uint256 price = _feedPrice();
        if (price != 0 && price != _state().lastPrice) _state().lastPrice = price;
        emit BookUpdated(_state().vault, _state().fundingIndex, _effectiveSupply(), _goodPrice());
    }
}
