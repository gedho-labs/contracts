// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ISeriesToken} from "../interfaces/ISeriesToken.sol";
import {Series, Status} from "../types/GedhoTypes.sol";
import {WindDownRedemption} from "../types/SeriesState.sol";
import {SeriesSettlement} from "./SeriesSettlement.sol";

/// @notice A series that was open when the vault wound down. One pack is worth its shares in the wind-down.
/// Yield gets that first up to its limit, Fix gets the rest and all of the asset, so Fix and Yield
/// together are always the pack.
abstract contract SeriesWindDown is SeriesSettlement {
    using SafeERC20 for IERC20;

    uint256 private constant ASSET_PER_SHARE_SCALE = 1e36;

    /// @dev The limit of Yield is its claim at the last report.
    function beginWindDown() external override onlyVault {
        uint256 seriesId = _s().currentSeries;
        if (seriesId == 0) return;
        Series storage s = _s().series[seriesId];
        if (s.settled) return;
        int256 rise = VAULT.fundingIndex() - s.indexAtOpen;
        if (rise > 0) s.yieldLimit = Math.mulDiv(uint256(rise), s.sharesPerPack, P.SHARE_UNIT);
        emit SeriesWoundDown(seriesId, s.packs, s.yieldLimit);
    }

    function windDownRedeem(uint256 fix, uint256 yield)
        external
        override
        nonReentrant
        returns (uint256 usdg, uint256 asset)
    {
        Series storage s = _current();
        if (s.settled) revert AlreadySettled();
        Status base = VAULT.baseStatus();
        if (base != Status.WindDown) revert StatusForbids(base);
        uint256 seriesId = _s().currentSeries;
        WindDownRedemption storage w = _s().windDown[seriesId][msg.sender];
        if (fix != 0) {
            ISeriesToken(s.fix).burn(msg.sender, fix);
            w.fix += fix;
            s.fixRedeemed += fix;
        }
        if (yield != 0) {
            ISeriesToken(s.yield).burn(msg.sender, yield);
            w.yield += yield;
            s.yieldRedeemed += yield;
        }
        _exchange(s);

        (uint256 usdgPerShare, uint256 assetPerShare) = VAULT.windDownPerShare();
        uint256 pack = Math.mulDiv(s.sharesPerPack, usdgPerShare, P.SHARE_UNIT);
        uint256 yieldPart = Math.min(s.yieldLimit, pack);
        usdg = (w.fix * (pack - yieldPart) + w.yield * yieldPart) / P.SHARE_PRICE_SCALE - w.usdg;
        asset = Math.mulDiv(
            Math.mulDiv(w.fix, s.sharesPerPack, P.SHARE_UNIT), assetPerShare, ASSET_PER_SHARE_SCALE
        ) - w.asset;
        w.usdg += usdg;
        w.asset += asset;
        emit WindDownRedeemed(seriesId, msg.sender, fix, yield, usdg, asset);
        if (usdg != 0) USDG.safeTransfer(msg.sender, usdg);
        if (asset != 0) IERC20(VAULT.market().terms().asset).safeTransfer(msg.sender, asset);
    }

    /// @dev Burns the locked shares of the packs that are redeemed on either side, and takes what they
    /// earned so far. A pack that is still whole can still be merged.
    function _exchange(Series storage s) private {
        uint256 top = Math.max(s.fixRedeemed, s.yieldRedeemed);
        uint256 shares = Math.mulDiv(s.sharesPerPack, top, P.SHARE_UNIT, Math.Rounding.Ceil)
            - Math.mulDiv(s.sharesPerPack, s.packsExchanged, P.SHARE_UNIT, Math.Rounding.Ceil);
        s.packsExchanged = top;
        s.lockedShares -= shares;
        VAULT.windDownClaim(shares);
    }
}
