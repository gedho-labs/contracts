// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {Book} from "../types/GedhoTypes.sol";
import {BookMath} from "./BookMath.sol";

/// @notice How large the short and the asset must be to bring a book back to 2x. Sizes are multiples of
/// the lot of the market, and `scale` is its valueScale.
library PositionMath {
    using SafeCast for int256;
    using SafeCast for uint256;

    /// @dev 100% in basis points.
    uint256 private constant ONE = 10_000;

    /// @notice Short to close while selling as much of the asset, so that the book is at 2x again. Zero
    /// when it is already there, and at most the whole short.
    function reduction(Book memory b, uint256 price, uint256 scale, uint256 lot)
        internal
        pure
        returns (uint256 size)
    {
        int256 money = BookMath.equity(b, price, scale) + b.capitalCash.toInt256();
        int256 missing = (b.shortSize * price).toInt256() - 2 * money * scale.toInt256();
        if (missing <= 0) return 0;
        size = Math.ceilDiv(uint256(missing), 3 * price);
        size = Math.min(Math.ceilDiv(size, lot) * lot, b.shortSize);
    }

    /// @notice Short at 2x for a book worth `nav`: two thirds of its value, rounded down.
    function targetShort(int256 nav, uint256 price, uint256 scale, uint256 lot)
        internal
        pure
        returns (uint256)
    {
        if (nav <= 0) return 0;
        return Math.mulDiv(uint256(nav), 2 * scale, 3 * price) / lot * lot;
    }

    /// @notice Short of a new opening: the target, but no more than the asset that the book has or can
    /// buy with its capital at the worst price.
    function reopenSize(
        Book memory b,
        int256 nav,
        uint256 price,
        uint256 scale,
        uint256 lot,
        uint256 toleranceBps
    ) internal pure returns (uint256) {
        uint256 buyable = Math.mulDiv(b.capitalCash, scale * ONE, price * (ONE + toleranceBps));
        return Math.min(targetShort(nav, price, scale, lot), (b.asset + buyable) / lot * lot);
    }

    /// @notice USDG that buys `asset` at the worst price that a trade accepts, rounded up.
    function purchaseCost(uint256 asset, uint256 price, uint256 scale, uint256 toleranceBps)
        internal
        pure
        returns (uint256)
    {
        return Math.mulDiv(asset, price * (ONE + toleranceBps), scale * ONE, Math.Rounding.Ceil);
    }

    /// @notice Short that a guard closes: what brings all three books together back to 2x, at most the
    /// whole short. A single book would leave the account above 2x while a round is large.
    function guardSize(
        Book memory vault,
        Book memory entry,
        Book memory leaving,
        uint256 price,
        uint256 scale,
        uint256 lot
    ) internal pure returns (uint256) {
        Book memory all;
        all.shortNotional = vault.shortNotional + entry.shortNotional + leaving.shortNotional;
        all.collateral = vault.collateral + entry.collateral + leaving.collateral;
        all.adjustment = vault.adjustment + entry.adjustment + leaving.adjustment;
        all.capitalCash = vault.capitalCash + entry.capitalCash + leaving.capitalCash;
        all.shortSize = vault.shortSize + entry.shortSize + leaving.shortSize;
        return reduction(all, price, scale, lot);
    }

    /// @notice Shares a reduction of the short by the short of each book. The part of a round book is
    /// rounded down to a lot. The rest goes to the vault up to its short, then to the leaving book, then
    /// to the entry book.
    function share(uint256 size, uint256 vault, uint256 entry, uint256 leaving, uint256 lot)
        internal
        pure
        returns (uint256 toVault, uint256 toEntry, uint256 toLeaving)
    {
        uint256 total = vault + entry + leaving;
        if (total == 0) return (0, 0, 0);
        size = Math.min(size, total);
        toEntry = Math.mulDiv(size, entry, total) / lot * lot;
        toLeaving = Math.mulDiv(size, leaving, total) / lot * lot;
        uint256 rest = size - toEntry - toLeaving;
        toVault = Math.min(rest, vault);
        rest -= toVault;
        uint256 more = Math.min(rest, leaving - toLeaving);
        toLeaving += more;
        toEntry += rest - more;
    }
}
