// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ReportBooks} from "../libraries/ReportBooks.sol";
import {Report, ReportKind, Status} from "../types/GedhoTypes.sol";
import {VaultSeries} from "./VaultSeries.sol";

/// @notice Reports that the oracle accepted change the books.
abstract contract VaultReports is VaultSeries {
    function simulateReport(Report calldata report)
        external
        view
        override
        returns (int256 shortSize, int256 cash, uint256 notional)
    {
        return ReportBooks.simulate(_state(), report, _reportPrice(), VALUE_SCALE);
    }

    function applyReport(Report calldata r, bool exceptional)
        external
        override
        onlyOracle
        nonReentrant
    {
        uint256 before = _statusWord();
        ReportBooks.Context memory x = ReportBooks.Context({
            price: exceptional ? _reportPrice() : 0,
            roundPrice: r.liquidated ? _roundPrice(r.liquidationRoundId) : 0,
            supply: _effectiveSupply(),
            scale: VALUE_SCALE,
            lot: LOT,
            liquidationMarginBps: LIQUIDATION_MARGIN_BPS,
            feed: PRICE_FEED
        });
        ReportBooks.accept(_state(), r, exceptional, x);
        if (r.kind == ReportKind.Hourly) _state().reportedHour = r.time;
        if (exceptional && _state().baseStatus == Status.NoShort && _allShort() != 0) {
            _setBase(Status.Normal);
        }
        _state().holds &= ~REPORT_HOLDS;
        _recordBook();
        _judge();
        _statusChanged(before);
    }

    function setReportHold(uint256 reason, bool active) external override onlyOracle {
        uint256 before = _statusWord();
        reason &= REPORT_HOLDS;
        if (active) _state().holds |= reason;
        else _state().holds &= ~reason;
        _statusChanged(before);
    }

    /// @dev The oracle checked that the round has a positive price.
    function _roundPrice(uint80 roundId) private view returns (uint256) {
        (, int256 answer,,,) = PRICE_FEED.getRoundData(roundId);
        return uint256(answer);
    }
}
