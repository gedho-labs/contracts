// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {BookMath} from "../libraries/BookMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {Book, Status} from "../types/GedhoTypes.sol";
import {VaultExit} from "./VaultExit.sol";

/// @notice Charges the protocol fee of a series that ended, and pays its Yield.
abstract contract VaultSeries is VaultExit {
    using StatusRules for Status;
    using BookMath for Book;
    using SafeCast for int256;
    using SafeCast for uint256;

    function chargeFee(uint256 seriesId, uint256 rate, int256 indexAtOpen)
        external
        override
        nonReentrant
        returns (int256)
    {
        if (msg.sender != SERIES) revert NotSeries();
        (uint256 ticketId, uint256 notAsked) =
            TicketMath.chargeFee(_state(), seriesId, rate, indexAtOpen, _effectiveSupply());
        // The settlement goes on when Lighter refuses; the ticket stays, and the request is sent again.
        if (notAsked != 0 && !_tryWithdraw(notAsked)) {
            emit WithdrawalRefused(ticketId, notAsked);
        }
        _recordBook();
        return _state().fundingIndex;
    }

    function settleSeries(uint256 seriesId, uint256 usdg)
        external
        override
        nonReentrant
        returns (uint256 sharesBurned)
    {
        if (msg.sender != SERIES) revert NotSeries();
        _status().requireNormalOrNoShort();

        _needReset();
        uint256 paid;
        if (usdg != 0) {
            int256 box = _state().vault.box();
            if (usdg.toInt256() > box) revert BoxTooSmall(box);
            sharesBurned = _burnForPayment(usdg);
            uint256 ticketId;
            uint256 notAsked;
            (paid, ticketId, notAsked) = TicketMath.paySeries(_state(), seriesId, usdg);
            // First, so that a caller who leaves too little gas for it has too little for the rest. The
            // settlement goes on when Lighter refuses; the ticket stays, and the request is sent again.
            if (notAsked != 0 && !_tryWithdraw(notAsked)) {
                emit WithdrawalRefused(ticketId, notAsked);
            }
        }
        emit SeriesPaid(seriesId, usdg, sharesBurned);
        _recordBook();
        if (paid != 0) _paySeries(seriesId, paid);
    }

    /// @dev Shares of the value of the payment, so the price of the others does not fall. At the price
    /// before the payment.
    function _burnForPayment(uint256 usdg) private returns (uint256 shares) {
        uint256 value = _state().vault.nav(_lastPrice(), VALUE_SCALE).toUint256();
        shares = Math.mulDiv(usdg, _effectiveSupply(), value, Math.Rounding.Ceil);
        _burn(SERIES, shares);
    }
}
