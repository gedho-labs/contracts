// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ISeriesToken} from "../interfaces/ISeriesToken.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Book, Series, Status} from "../types/GedhoTypes.sol";
import {SeriesPacks} from "./SeriesPacks.sol";

/// @notice Settles a series that ended. Yield becomes USDG, and Fix becomes FV.
abstract contract SeriesSettlement is SeriesPacks {
    using StatusRules for Status;
    using BookMath for Book;
    using SafeCast for int256;
    using SafeERC20 for IERC20;

    modifier onlyVault() {
        if (msg.sender != address(VAULT)) revert NotVault();
        _;
    }

    // ---------------------------------------------------------------- settlement

    /// @dev During a pause only the guardian or Admin settles, so that nobody else fixes the values of a
    /// series while a fault may be in them.
    function settle() external override nonReentrant {
        if (CONTROL.paused()) _onlyGuardianOrAdmin();
        Series storage s = _current();
        _requireSettlementAllowed(s);
        uint256 seriesId = _s().currentSeries;
        // First, so that the Yield is counted after the fee, and Fix keeps its value.
        int256 index = VAULT.chargeFee(seriesId, s.feeRate, s.indexAtOpen);
        uint256 price = VAULT.sharePrice();
        uint256 packs = s.packs;
        (uint256 packValue,, uint256 yieldValue) = _values(s, price, index);
        uint256 usdg = Math.min(Math.mulDiv(yieldValue, packs, P.SHARE_PRICE_SCALE), _box());

        // Also without a payment, because the vault needs a new reset. Until it returns, others see the
        // series as it was.
        uint256 burned = VAULT.settleSeries(seriesId, usdg);
        uint256 left = s.lockedShares - burned;
        s.settled = true;
        s.packsAtSettlement = packs;
        s.yieldUsdg = usdg;
        s.lockedShares = left;
        s.fixShares = left;
        emit SeriesSettled(seriesId, price, index, packs, packValue, yieldValue, usdg, burned, left);
    }

    function _requireSettlementAllowed(Series storage s) private view {
        if (s.settled) revert AlreadySettled();
        uint64 maturity = s.maturity;
        if (block.timestamp < maturity) revert SeriesNotMatured(maturity);
        VAULT.status().requireNormalOrNoShort();
        uint64 hour = _freshHour();
        if (hour < maturity) revert ReportNotFresh(hour);
        _requireStillPosition();
        // Fails without a price that can be trusted.
        VAULT.assetPrice();
    }

    /// @dev What the Funding Box can pay.
    function _box() private view returns (uint256) {
        return SignedMath.max(VAULT.book().box(), 0).toUint256();
    }

    function fundSeries(uint256 seriesId, uint256 usdg) external override onlyVault {
        Series storage s = _s().series[seriesId];
        uint256 total = s.yieldUsdgFunded + usdg;
        s.yieldUsdgFunded = total;
        emit SeriesFunded(seriesId, usdg, total);
    }

    // ---------------------------------------------------------------- claims

    function redeemYield(uint256 seriesId, uint256 amount, address to)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 usdg)
    {
        Series storage s = _settled(seriesId, amount);
        uint256 total = s.yieldUsdg;
        uint256 funded = s.yieldUsdgFunded;
        if (funded < total) revert YieldNotFunded(total - funded);

        // First, so that a series without packs fails with the balance.
        ISeriesToken(s.yield).burn(msg.sender, amount);
        usdg = Math.mulDiv(total, amount, s.packsAtSettlement);
        emit YieldRedeemed(seriesId, msg.sender, to, amount, usdg);
        USDG.safeTransfer(to, usdg);
    }

    function redeemFix(uint256 seriesId, uint256 amount, address to)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 shares)
    {
        Series storage s = _settled(seriesId, amount);
        ISeriesToken(s.fix).burn(msg.sender, amount);
        shares = Math.mulDiv(s.fixShares, amount, s.packsAtSettlement);
        s.lockedShares -= shares;
        emit FixRedeemed(seriesId, msg.sender, to, amount, shares);
        IERC20(address(VAULT)).safeTransfer(to, shares);
    }

    function _settled(uint256 seriesId, uint256 amount) private view returns (Series storage s) {
        if (amount == 0) revert ZeroAmount();
        s = _s().series[seriesId];
        if (!s.settled) revert NotSettled();
    }

    // ---------------------------------------------------------------- values

    function packValues(uint256 seriesId)
        external
        view
        override
        returns (uint256 packValue, uint256 fixValue, uint256 yieldValue)
    {
        Series storage s = _s().series[seriesId];
        if (s.openedAt == 0) revert NoSeries();
        uint256 price = VAULT.sharePrice();
        if (!s.settled) return _values(s, price, VAULT.fundingIndex());

        uint256 packs = s.packsAtSettlement;
        if (packs == 0) return (0, 0, 0);
        fixValue = Math.mulDiv(s.fixShares, price, packs);
        yieldValue = Math.mulDiv(s.yieldUsdg, P.SHARE_PRICE_SCALE, packs);
        packValue = fixValue + yieldValue;
    }

    /// @dev Yield gets the funding since the opening, at most the whole pack. Fix gets the rest.
    function _values(Series storage s, uint256 price, int256 index)
        private
        view
        returns (uint256 packValue, uint256 fixValue, uint256 yieldValue)
    {
        uint256 k = s.sharesPerPack;
        uint256 gain = SignedMath.max(index - s.indexAtOpen, 0).toUint256();
        packValue = Math.mulDiv(k, price, P.SHARE_UNIT);
        yieldValue = Math.min(packValue, Math.mulDiv(gain, k, P.SHARE_UNIT));
        fixValue = packValue - yieldValue;
    }
}
