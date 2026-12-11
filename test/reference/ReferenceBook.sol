// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {Book} from "../../src/types/GedhoTypes.sol";

/// @notice The expected numbers of one set of books. Written for clarity, not for gas, and apart from
/// the contracts, so that tests can compare both.
library ReferenceBook {
    function valueDown(uint256 asset, uint256 price, uint256 scale) internal pure returns (int256) {
        return int256(asset * price / scale);
    }

    function valueUp(uint256 asset, uint256 price, uint256 scale) internal pure returns (int256) {
        return int256(Math.ceilDiv(asset * price, scale));
    }

    /// @notice Division towards minus infinity.
    function floorDiv(int256 a, uint256 b) internal pure returns (int256) {
        return a >= 0 ? a / int256(b) : -int256(Math.ceilDiv(uint256(-a), b));
    }

    function box(Book memory b) internal pure returns (int256) {
        return int256(b.boxCash) + b.boxReceivable;
    }

    function equity(Book memory b, uint256 price, uint256 scale) internal pure returns (int256) {
        return b.collateral + b.shortNotional - valueUp(b.shortSize, price, scale) + b.adjustment;
    }

    function nav(Book memory b, uint256 price, uint256 scale) internal pure returns (int256) {
        return
            valueDown(b.asset, price, scale) + equity(b, price, scale) + int256(b.capitalCash)
                + box(b);
    }

    /// @notice USD per share, 18 decimals.
    function sharePrice(Book memory b, uint256 price, uint256 supply, uint256 scale)
        internal
        pure
        returns (uint256)
    {
        return uint256(nav(b, price, scale)) * P.SHARE_PRICE_SCALE / supply;
    }

    /// @notice Equity over the value of the short, 1e18 is 100%.
    function marginRatio(Book memory b, uint256 price, uint256 scale)
        internal
        pure
        returns (int256)
    {
        return floorDiv(equity(b, price, scale) * 1e18, uint256(valueUp(b.shortSize, price, scale)));
    }

    /// @notice Asset price at which the book is at 2x, 8 decimals. Zero without a short.
    function referencePrice(Book memory b, uint256 scale) internal pure returns (uint256) {
        if (b.shortSize == 0) return 0;
        int256 money = b.collateral + b.shortNotional + b.adjustment + int256(b.capitalCash);
        return money > 0 ? uint256(money) * 2 * scale / (3 * b.shortSize) : 0;
    }

    /// @notice Short to close, while selling as much of the asset, so that the book is at 2x again.
    function reduction(Book memory b, uint256 price, uint256 scale, uint256 lot)
        internal
        pure
        returns (uint256 size)
    {
        int256 money = equity(b, price, scale) + int256(b.capitalCash);
        int256 missing = int256(b.shortSize * price) - 2 * money * int256(scale);
        if (missing <= 0) return 0;
        size = Math.ceilDiv(uint256(missing), 3 * price);
        size = Math.ceilDiv(size, lot) * lot;
        if (size > b.shortSize) size = b.shortSize;
    }

    function openShort(Book memory b, uint256 size, uint256 notional) internal pure {
        b.shortSize += size;
        b.shortNotional += int256(notional);
    }

    function closeShort(Book memory b, uint256 size, uint256 notional) internal pure {
        b.shortSize -= size;
        b.shortNotional -= int256(notional);
    }

    /// @notice Books the funding of one hour.
    /// @return change Of the index, USD for one share with 18 decimals.
    function applyFunding(Book memory b, int256 funding, uint256 supply)
        internal
        pure
        returns (int256 change)
    {
        change = floorDiv(funding * int256(P.SHARE_PRICE_SCALE), supply);
        if (funding >= 0) {
            b.boxReceivable += funding;
        } else {
            int256 fromBox = int256(Math.min(uint256(box(b)), uint256(-funding)));
            b.boxReceivable -= fromBox;
            b.adjustment -= -funding - fromBox;
        }
    }
}
