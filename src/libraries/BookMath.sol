// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {Book} from "../types/GedhoTypes.sol";

/// @notice Formulas of one set of books. Assets round down, liabilities round up.
/// @dev `scale` is the valueScale of the market.
library BookMath {
    using SafeCast for int256;
    using SafeCast for uint256;

    // ---------------------------------------------------------------- rounding

    /// @notice USDG value of the asset that is owned.
    function valueDown(uint256 asset, uint256 price, uint256 scale) internal pure returns (int256) {
        return Math.mulDiv(asset, price, scale).toInt256();
    }

    /// @notice USDG value of the asset that is owed.
    function valueUp(uint256 asset, uint256 price, uint256 scale) internal pure returns (int256) {
        return Math.mulDiv(asset, price, scale, Math.Rounding.Ceil).toInt256();
    }

    /// @notice a * factor / divisor, rounded towards minus infinity.
    function mulDivFloor(int256 a, uint256 factor, uint256 divisor) internal pure returns (int256) {
        if (a >= 0) return Math.mulDiv(uint256(a), factor, divisor).toInt256();
        return -Math.mulDiv((-a).toUint256(), factor, divisor, Math.Rounding.Ceil).toInt256();
    }

    // ---------------------------------------------------------------- values

    /// @notice The whole Funding Box, in the vault and at Lighter.
    function box(Book memory b) internal pure returns (int256) {
        return b.boxCash.toInt256() + b.boxReceivable;
    }

    /// @notice Value of the short: collateral, profit or loss, adjustment.
    function equity(Book memory b, uint256 price, uint256 scale) internal pure returns (int256) {
        return b.collateral + b.shortNotional + b.adjustment - valueUp(b.shortSize, price, scale);
    }

    function nav(Book memory b, uint256 price, uint256 scale) internal pure returns (int256) {
        return valueDown(b.asset, price, scale) + equity(b, price, scale) + b.capitalCash.toInt256()
            + box(b);
    }

    /// @notice USD for one share, 18 decimals. Zero without shares, or when nothing is left for them.
    function sharePrice(Book memory b, uint256 price, uint256 supply, uint256 scale)
        internal
        pure
        returns (uint256)
    {
        int256 total = nav(b, price, scale);
        if (total <= 0 || supply == 0) return 0;
        return Math.mulDiv(uint256(total), P.SHARE_PRICE_SCALE, supply);
    }

    /// @notice Equity over the value of the short, 1e18 is 100%. The largest number without a short.
    function marginRatio(Book memory b, uint256 price, uint256 scale)
        internal
        pure
        returns (int256)
    {
        uint256 value = uint256(valueUp(b.shortSize, price, scale));
        if (value == 0) return type(int256).max;
        return mulDivFloor(equity(b, price, scale), 1e18, value);
    }

    /// @notice Asset price at which the book is at 2x, 8 decimals. Zero without a short.
    function referencePrice(Book memory b, uint256 scale) internal pure returns (uint256) {
        if (b.shortSize == 0) return 0;
        int256 money = b.collateral + b.shortNotional + b.adjustment + b.capitalCash.toInt256();
        if (money <= 0) return 0;
        return Math.mulDiv(uint256(money), 2 * scale, 3 * b.shortSize);
    }

    // ---------------------------------------------------------------- changes

    function openShort(Book storage b, uint256 size, uint256 notional) internal {
        b.shortSize += size;
        b.shortNotional += notional.toInt256();
    }

    function closeShort(Book storage b, uint256 size, uint256 notional) internal {
        b.shortSize -= size;
        b.shortNotional -= notional.toInt256();
    }

    /// @notice Books funding at Lighter. What the box cannot pay is a loss of the capital.
    function addFunding(Book storage b, int256 funding) internal {
        if (funding >= 0) {
            b.boxReceivable += funding;
        } else {
            uint256 owed = (-funding).toUint256();
            int256 fromBox = Math.min(box(b).toUint256(), owed).toInt256();
            b.boxReceivable -= fromBox;
            b.adjustment -= owed.toInt256() - fromBox;
        }
    }

    /// @notice Protocol fee of a series at settlement: `rate` of the rise of the index above `floor`, for
    /// all shares, at most the box. The box pays it, first from Lighter, so that the Yield of the series
    /// keeps the money in the vault. The fee never reaches the capital, because the box covers the rise of
    /// the index since the series opened.
    /// @param floor The higher of the index when the series opened and the peak of the index.
    /// @return fee USDG, rounded down.
    /// @return fromCash Part of the fee that was in the vault. The rest is at Lighter.
    /// @return drop Fall of the index, rounded up.
    function chargeFee(Book storage b, int256 index, int256 floor, uint256 rate, uint256 supply)
        internal
        returns (uint256 fee, uint256 fromCash, uint256 drop)
    {
        if (index <= floor || supply == 0) return (0, 0, 0);
        fee = Math.mulDiv(uint256(index - floor), rate * supply, 1e18 * P.SHARE_PRICE_SCALE);
        fee = Math.min(fee, SignedMath.max(box(b), 0).toUint256());
        uint256 atLighter = Math.min(SignedMath.max(b.boxReceivable, 0).toUint256(), fee);
        fromCash = fee - atLighter;
        b.boxReceivable -= atLighter.toInt256();
        b.boxCash -= fromCash;
        drop = Math.mulDiv(fee, P.SHARE_PRICE_SCALE, supply, Math.Rounding.Ceil);
    }

    /// @notice The box pays the capital for a cost, as far as it can.
    function payCost(Book storage b, uint256 cost) internal returns (uint256 fromBox) {
        fromBox = Math.min(box(b).toUint256(), cost);
        b.boxReceivable -= fromBox.toInt256();
        b.collateral += fromBox.toInt256();
    }
}
