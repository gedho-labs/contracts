// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {IVaultErrors} from "../interfaces/IGedhoVault.sol";
import {Book} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {BookMath} from "./BookMath.sol";

/// @notice How the entry book of a round joins the vault, or goes back. Deployed on its own, so that
/// the vault stays below the size limit.
library EntryMath {
    using BookMath for Book;

    uint256 private constant ONE = 10_000;
    using SafeCast for int256;
    using SafeCast for uint256;

    struct Join {
        uint256 shares;
        /// @dev Asset the vault takes.
        uint256 asset;
        /// @dev Asset the short needs.
        uint256 need;
        /// @dev All USDG of the book, in the vault and at Lighter.
        int256 cash;
        /// @dev Part of the cash that joins the Funding Box.
        uint256 box;
        /// @dev Part of the cash that joins the capital. Negative only with negative cash.
        int256 capital;
        /// @dev Most capital the book may bring.
        int256 limit;
    }

    /// @notice Sizes of an entry worth `value` in a vault worth `nav`: the short, rounded down to a lot,
    /// and the asset trade. A purchase is limited to what the USDG buys at the worst price.
    /// @param price Chainlink price, 8 decimals.
    /// @param toleranceBps Worst price of a purchase above `price`.
    function plan(
        Book memory v,
        uint256 nav,
        uint256 value,
        uint256 usdg,
        uint256 asset,
        uint256 price,
        uint256 scale,
        uint256 lot,
        uint256 toleranceBps
    ) external pure returns (uint256 size, bool sellsAsset, uint256 assetLimit) {
        size = Math.mulDiv(value, v.shortSize, nav) / lot * lot;
        uint256 target = Math.mulDiv(value, v.asset, nav, Math.Rounding.Ceil);
        sellsAsset = asset > target;
        if (sellsAsset) return (size, true, asset - target);
        uint256 affordable = Math.mulDiv(usdg, scale * ONE, price * (ONE + toleranceBps));
        assetLimit = Math.min(target - asset, affordable);
    }

    /// @notice Moves the entry book with its short into the vault. The entry book is left as it was.
    /// @param price Asset price, 8 decimals.
    /// @param supply Shares of the vault before the join.
    /// @param lot Unless zero, the asset must fit the short within a lot first.
    /// @return shares For the entry.
    /// @return refundAsset Asset that goes back.
    /// @return inVault USDG that goes back, in the vault.
    /// @return atLighter USDG that goes back, still at Lighter.
    function joinVault(
        VaultState storage s,
        uint256 price,
        uint256 supply,
        uint256 scale,
        uint256 lot
    ) external returns (uint256 shares, uint256 refundAsset, uint256 inVault, uint256 atLighter) {
        Book memory b = s.entry;
        Join memory j = terms(s.vault, b, price, supply, scale);
        if (lot != 0) _requireAssetTraded(b.asset, j, lot);
        (inVault, atLighter) = place(s.vault, b, j);
        return (j.shares, b.asset - j.asset, inVault, atLighter);
    }

    /// @notice Gives the entry book back. A loss larger than its USDG is paid with its asset, at the
    /// price of the round. The entry book is left as it was.
    /// @return refundAsset Asset that goes back.
    /// @return inVault USDG that goes back, in the vault.
    /// @return atLighter USDG that goes back, still at Lighter.
    function refund(VaultState storage s, uint256 scale)
        external
        returns (uint256 refundAsset, uint256 inVault, uint256 atLighter)
    {
        uint256 loss;
        (inVault, atLighter, loss) = settle(s.vault, s.entry);
        refundAsset = s.entry.asset;
        if (loss > 0) {
            uint256 kept =
                Math.min(refundAsset, Math.mulDiv(loss, scale, s.entryPrice, Math.Rounding.Ceil));
            s.vault.asset += kept;
            refundAsset -= kept;
        }
    }

    /// @notice Moves the cash of a book that joins into the vault: the box from the vault first, the
    /// capital from Lighter first. Asset and short join as they are.
    /// @return inVault USDG of the book that is left, in the vault.
    /// @return atLighter USDG of the book that is left, still at Lighter.
    function place(Book storage v, Book memory b, Join memory j)
        internal
        returns (uint256 inVault, uint256 atLighter)
    {
        int256 vaultCash = (b.capitalCash + b.boxCash).toInt256();
        int256 lighterCash = j.cash - vaultCash;
        int256 boxInVault = SignedMath.min(vaultCash, j.box.toInt256());
        int256 boxAtLighter = j.box.toInt256() - boxInVault;
        int256 capitalAtLighter = SignedMath.min(lighterCash - boxAtLighter, j.capital);
        int256 capitalInVault = j.capital - capitalAtLighter;
        vaultCash -= boxInVault + capitalInVault;
        lighterCash -= boxAtLighter + capitalAtLighter;

        v.asset += j.asset;
        v.shortSize += b.shortSize;
        v.collateral += capitalAtLighter;
        v.capitalCash += capitalInVault.toUint256();
        v.boxCash += boxInVault.toUint256();
        // What the book owes Lighter is a negative capital there, paid by more capital from the vault.
        v.boxReceivable += boxAtLighter;
        return (vaultCash.toUint256(), lighterCash.toUint256());
    }

    /// @notice USDG of a book without a short that goes back. A debt at Lighter is paid with its USDG in
    /// the vault first; the vault bears the rest, `loss`.
    function settle(Book storage v, Book memory b)
        internal
        returns (uint256 inVault, uint256 atLighter, uint256 loss)
    {
        int256 vaultCash = (b.capitalCash + b.boxCash).toInt256();
        int256 lighterCash = b.collateral + b.shortNotional + b.adjustment + b.boxReceivable;
        if (lighterCash < 0) {
            int256 paid = SignedMath.min(vaultCash, -lighterCash);
            v.capitalCash += paid.toUint256();
            vaultCash -= paid;
            loss = (-lighterCash - paid).toUint256();
            v.collateral += lighterCash;
            lighterCash = 0;
        }
        return (vaultCash.toUint256(), lighterCash.toUint256(), loss);
    }

    /// @notice Asset a short of `size` brings into the vault: as much per unit as the vault holds, or
    /// one for one, at most `asset`, when the vault has no short.
    function assetNeed(Book memory v, uint256 size, uint256 asset) internal pure returns (uint256) {
        if (v.shortSize == 0) return Math.min(asset, size);
        return Math.mulDiv(size, v.asset, v.shortSize, Math.Rounding.Ceil);
    }

    /// @param b The book that joins, with its short.
    function terms(Book memory v, Book memory b, uint256 price, uint256 supply, uint256 scale)
        internal
        pure
        returns (Join memory j)
    {
        uint256 size = b.shortSize;
        j.cash = b.collateral + b.shortNotional + b.adjustment + b.boxReceivable
            + (b.capitalCash + b.boxCash).toInt256();
        int256 nav = v.nav(price, scale);
        int256 shortValue = BookMath.valueUp(size, price, scale);
        if (v.shortSize == 0) return _joinWithoutShort(v, b, j, price, supply, scale, nav);

        j.need = assetNeed(v, size, b.asset);
        j.asset = Math.min(b.asset, j.need);
        int256 box = v.box();
        j.box = Math.min(
            Math.mulDiv(size, box.toUint256(), v.shortSize, Math.Rounding.Ceil),
            SignedMath.max(j.cash, 0).toUint256()
        );
        int256 owned = v.equity(price, scale) + v.capitalCash.toInt256();
        j.limit = SignedMath.max(
            BookMath.mulDivFloor(owned, size, v.shortSize) + shortValue
                + BookMath.valueUp(j.need - j.asset, price, scale),
            0
        );
        j.capital = SignedMath.min(j.cash - j.box.toInt256(), j.limit);

        int256 value =
            BookMath.valueDown(j.asset, price, scale) + j.capital - shortValue + j.box.toInt256();
        j.shares = Math.mulDiv(size, supply, v.shortSize);
        if (nav > 0) j.shares = Math.min(j.shares, _part(value, supply, nav));
        if (box > 0) j.shares = Math.min(j.shares, Math.mulDiv(j.box, supply, uint256(box)));
    }

    /// @dev The vault lost its short while the book opened one. The book brings its short at one and a
    /// half times its value, and a box for the shares it gets.
    function _joinWithoutShort(
        Book memory v,
        Book memory b,
        Join memory j,
        uint256 price,
        uint256 supply,
        uint256 scale,
        int256 nav
    ) private pure returns (Join memory) {
        uint256 size = b.shortSize;
        j.need = assetNeed(v, size, b.asset);
        j.asset = j.need;
        int256 money = Math.mulDiv(3 * size, price, 2 * scale, Math.Rounding.Ceil).toInt256();
        j.capital = SignedMath.min(j.cash, money);
        j.limit = money;
        int256 value = BookMath.valueDown(j.asset, price, scale) + j.capital
            - BookMath.valueUp(size, price, scale);
        if (nav <= 0) return j;
        j.shares = _part(value, supply, nav);

        int256 box = v.box();
        if (box <= 0 || j.shares == 0) return j;
        j.box = Math.mulDiv(j.shares, uint256(box), supply, Math.Rounding.Ceil);
        if (j.box.toInt256() > j.capital) {
            j.shares = j.capital > 0 ? Math.mulDiv(uint256(j.capital), supply, uint256(box)) : 0;
            j.box = Math.mulDiv(j.shares, uint256(box), supply, Math.Rounding.Ceil);
        }
        j.capital -= j.box.toInt256();
        return j;
    }

    /// @dev The asset must fit the short, unless the difference is less than a lot. Extra asset waits
    /// for its sale only while the capital is short of the limit.
    function _requireAssetTraded(uint256 asset, Join memory j, uint256 lot) private pure {
        if (j.need >= asset + lot) revert IVaultErrors.AssetTradeIncomplete(j.need - asset);
        if (asset >= j.need + lot && j.cash - j.box.toInt256() < j.limit) {
            revert IVaultErrors.AssetTradeIncomplete(asset - j.need);
        }
    }

    /// @dev Shares of `value` at the value of the vault. Zero when it is not positive.
    function _part(int256 value, uint256 supply, int256 nav) private pure returns (uint256) {
        if (value <= 0) return 0;
        return Math.mulDiv(uint256(value), supply, uint256(nav));
    }
}
