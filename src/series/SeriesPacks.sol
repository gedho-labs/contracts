// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ISeriesToken} from "../interfaces/ISeriesToken.sol";
import {PackMath} from "../libraries/PackMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {TokenNames} from "../libraries/TokenNames.sol";
import {Series, Status} from "../types/GedhoTypes.sol";
import {SeriesBase} from "./SeriesBase.sol";
import {SeriesToken} from "./SeriesToken.sol";

/// @notice Opens a series, splits FV into Fix and Yield and joins them again.
abstract contract SeriesPacks is SeriesBase {
    using StatusRules for Status;
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- opening

    function openSeries() external override whenNotPaused nonReentrant returns (uint256 seriesId) {
        uint64 hour = _requireOpeningAllowed();
        uint256 price = VAULT.sharePrice();
        if (price == 0) revert SharesWorthless();

        seriesId = ++_s().currentSeries;
        Series storage s = _s().series[seriesId];
        s.openedAt = uint64(block.timestamp);
        s.maturity = hour + seriesLength();
        s.sharePriceAtOpen = price;
        s.indexAtOpen = VAULT.fundingIndex();
        s.sharesPerPack = P.SHARE_UNIT * P.SHARE_UNIT / price;
        // A new fee counts from the next series, so the owners of this one know theirs.
        s.feeRate = CONTROL.fee();
        (s.fix, s.yield) = _deployTokens(seriesId, s.maturity);
        emit SeriesOpened(
            seriesId, s.fix, s.yield, s.maturity, price, s.indexAtOpen, s.sharesPerPack, s.feeRate
        );
    }

    /// @return hour Last hour that was reported.
    function _requireOpeningAllowed() private view returns (uint64 hour) {
        Series storage last = _s().series[_s().currentSeries];
        bool over = last.settled && last.yieldUsdgFunded >= last.yieldUsdg;
        if (_s().currentSeries != 0 && !over) revert SeriesActive();
        VAULT.status().requireNormal();
        if (LIGHTER.desertMode()) revert LighterStopped();
        hour = _freshHour();
        _requireStillPosition();
        if (!VAULT.readyForSeries()) revert ResetMissing();
        // Fails without a price that can be trusted.
        VAULT.assetPrice();
    }

    function _deployTokens(uint256 seriesId, uint256 maturity)
        private
        returns (address fix, address yield)
    {
        bytes32 salt = bytes32(seriesId);
        string memory label = VAULT.market().label();
        fix = address(
            new SeriesToken{salt: salt}(
                TokenNames.fixName(label, maturity), TokenNames.fixSymbol(label, maturity)
            )
        );
        yield = address(
            new SeriesToken{salt: salt}(
                TokenNames.yieldName(label, maturity), TokenNames.yieldSymbol(label, maturity)
            )
        );
    }

    // ---------------------------------------------------------------- packs

    function split(uint256 packs, address to)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 sharesLocked)
    {
        Series storage s = _current();
        if (packs == 0) revert ZeroAmount();
        if (block.timestamp >= s.maturity) revert SeriesMatured();
        VAULT.baseStatus().requireNotWindDown();

        sharesLocked = _sharesToLock(s, packs);
        s.packs += packs;
        s.lockedShares += sharesLocked;
        emit Split(_s().currentSeries, msg.sender, to, packs, sharesLocked);

        IERC20(address(VAULT)).safeTransferFrom(msg.sender, address(this), sharesLocked);
        ISeriesToken(s.fix).mint(to, packs);
        ISeriesToken(s.yield).mint(to, packs);
    }

    function merge(uint256 packs, address to)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 sharesReturned)
    {
        Series storage s = _current();
        if (packs == 0) revert ZeroAmount();
        if (s.settled) revert AlreadySettled();

        // First, so that too many packs fail with the balance.
        ISeriesToken(s.fix).burn(msg.sender, packs);
        ISeriesToken(s.yield).burn(msg.sender, packs);
        sharesReturned = _sharesToReturn(s, packs);
        s.packs -= packs;
        s.lockedShares -= sharesReturned;
        emit Merged(_s().currentSeries, msg.sender, to, packs, sharesReturned);

        IERC20(address(VAULT)).safeTransfer(to, sharesReturned);
    }

    function previewSplit(uint256 packs) external view override returns (uint256 sharesLocked) {
        return _sharesToLock(_current(), packs);
    }

    function previewMerge(uint256 packs) external view override returns (uint256 sharesReturned) {
        return _sharesToReturn(_current(), packs);
    }

    function _sharesToLock(Series storage s, uint256 packs) private view returns (uint256) {
        return PackMath.sharesFor(packs, s.sharesPerPack);
    }

    function _sharesToReturn(Series storage s, uint256 packs) private view returns (uint256) {
        return Math.mulDiv(s.sharesPerPack, packs, P.SHARE_UNIT);
    }
}
