// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IVaultErrors} from "../interfaces/IGedhoVault.sol";
import {Book} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {BookMath} from "./BookMath.sol";
import {EntryMath} from "./EntryMath.sol";

/// @notice How the part of leaving shares is set apart from the vault, and how it is paid or joins
/// again. Deployed on its own, so that the vault stays below the size limit.
library ExitMath {
    using BookMath for Book;
    using SafeCast for int256;
    using SafeCast for uint256;

    /// @notice Moves the part of `shares` into the leaving book. Nothing changes when the vault has a
    /// short and the part of it is below one lot.
    /// @param supply Shares of the vault, with the leaving ones.
    /// @param price Asset price, 8 decimals.
    /// @return size Short to close, a multiple of the lot.
    /// @return asset Asset to sell.
    function carve(
        VaultState storage s,
        uint256 shares,
        uint256 supply,
        uint256 price,
        uint256 scale,
        uint256 lot
    ) external returns (uint256 size, uint256 asset) {
        Book storage v = s.vault;
        uint256 total = v.shortSize;
        size = Math.mulDiv(shares, total, supply) / lot * lot;
        if (total != 0 && size == 0) return (0, 0);
        // The asset follows the rounded short, so that the vault keeps both in step.
        asset =
            total != 0 ? Math.mulDiv(size, v.asset, total) : Math.mulDiv(shares, v.asset, supply);
        int256 navBefore = v.nav(price, scale);

        Book memory b;
        b.asset = asset;
        b.shortSize = size;
        b.collateral =
            BookMath.mulDivFloor(v.collateral + v.shortNotional + v.adjustment, shares, supply);
        b.capitalCash = Math.mulDiv(shares, v.capitalCash, supply);
        uint256 box = Math.mulDiv(shares, v.box().toUint256(), supply);
        b.boxCash = Math.min(box, Math.mulDiv(shares, v.boxCash, supply));
        b.boxReceivable = (box - b.boxCash).toInt256();

        v.asset -= asset;
        v.shortSize -= size;
        v.collateral -= b.collateral;
        v.capitalCash -= b.capitalCash;
        v.boxCash -= b.boxCash;
        v.boxReceivable -= b.boxReceivable;

        // The shares that stay are worth no less than before, one unit included.
        int256 kept = -BookMath.mulDivFloor(-navBefore, supply - shares, supply);
        int256 missing = kept - v.nav(price, scale);
        if (missing > 0) {
            v.collateral += missing;
            b.collateral -= missing;
        }
        s.leaving = b;
        s.leavingShares = shares;
    }

    /// @notice Pays the leaving book. The part that is still short joins the vault again, for at most
    /// its part of the shares. All other asset must be sold first; less than a lot of it stays with the
    /// vault. Without a short the vault bears a loss larger than all of its USDG.
    /// @param price Asset price, 8 decimals. Only read when part of the short is left.
    /// @param supply Shares of the vault, without the leaving ones.
    /// @param size Short that the exit had to close.
    /// @return shares Leaving shares that come back.
    /// @return inVault USDG to pay, in the vault.
    /// @return atLighter USDG to pay, still at Lighter.
    function finish(
        VaultState storage s,
        uint256 price,
        uint256 supply,
        uint256 scale,
        uint256 lot,
        uint256 size
    ) external returns (uint256 shares, uint256 inVault, uint256 atLighter) {
        Book memory b = s.leaving;
        Book storage v = s.vault;
        if (b.shortSize == 0) {
            if (b.asset >= lot) revert IVaultErrors.AssetTradeIncomplete(b.asset);
            v.asset += b.asset;
            (inVault, atLighter,) = EntryMath.settle(v, b);
            return (0, inVault, atLighter);
        }
        EntryMath.Join memory j = EntryMath.terms(v, b, price, supply, scale);
        if (b.asset >= j.need + lot) revert IVaultErrors.AssetTradeIncomplete(b.asset - j.need);
        (inVault, atLighter) = EntryMath.place(v, b, j);
        v.asset += b.asset - j.asset;
        shares = Math.min(j.shares, Math.mulDiv(s.leavingShares, b.shortSize, size));
    }
}
