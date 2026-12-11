// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {Fill, Report} from "../../src/types/GedhoTypes.sol";

/// @notice When two reports are the same, which of their values is used, and which Chainlink round was
/// in force.
library ReferenceReports {
    /// @param lot Sizes may differ by one lot.
    function matches(Report memory a, Report memory b, uint256 lot) internal pure returns (bool) {
        if (
            a.kind != b.kind || a.number != b.number || a.time != b.time
                || a.liquidated != b.liquidated || a.liquidationRoundId != b.liquidationRoundId
                || a.fills.length != b.fills.length
        ) return false;
        if (
            !_usd(a.funding, b.funding) || !_usd(a.cash, b.cash)
                || !_usd(a.depositsCredited, b.depositsCredited)
                || !_usd(a.withdrawalsExecuted, b.withdrawalsExecuted)
                || !_usd(a.liquidatedNotional, b.liquidatedNotional)
                || !_size(a.shortSize, b.shortSize, lot)
                || !_size(a.liquidatedSize, b.liquidatedSize, lot)
        ) return false;
        for (uint256 i; i < a.fills.length; ++i) {
            Fill memory x = a.fills[i];
            Fill memory y = b.fills[i];
            if (
                x.commandId != y.commandId || x.priceRoundId != y.priceRoundId || x.done != y.done
                    || !_size(x.size, y.size, lot) || !_usd(x.notional, y.notional)
            ) return false;
        }
        return true;
    }

    /// @notice The values that favour nobody but the vault. Both reports must match.
    /// @param opens For each fill, whether it opens a short.
    function merge(Report memory a, Report memory b, bool[] memory opens)
        internal
        pure
        returns (Report memory r)
    {
        r = a;
        r.funding = SignedMath.min(a.funding, b.funding);
        r.cash = SignedMath.min(a.cash, b.cash);
        r.shortSize = Math.max(a.shortSize, b.shortSize);
        r.depositsCredited = Math.min(a.depositsCredited, b.depositsCredited);
        r.withdrawalsExecuted = Math.min(a.withdrawalsExecuted, b.withdrawalsExecuted);
        r.liquidatedSize = Math.max(a.liquidatedSize, b.liquidatedSize);
        r.liquidatedNotional = Math.max(a.liquidatedNotional, b.liquidatedNotional);
        for (uint256 i; i < r.fills.length; ++i) {
            (uint256 x, uint256 y) = (a.fills[i].notional, b.fills[i].notional);
            r.fills[i].notional = opens[i] ? Math.min(x, y) : Math.max(x, y);
            r.fills[i].size = Math.min(a.fills[i].size, b.fills[i].size);
        }
    }

    /// @notice Whether the round was the price at some moment from `from` to `to`.
    function inForce(IAggregatorV3 feed, uint80 roundId, uint256 from, uint256 to)
        internal
        view
        returns (bool)
    {
        (int256 answer, uint256 updatedAt) = _round(feed, roundId);
        if (answer <= 0 || updatedAt == 0 || updatedAt > to) return false;
        (uint80 latest,,,,) = feed.latestRoundData();
        if (roundId == latest) return true;
        (, uint256 nextAt) = _round(feed, roundId + 1);
        uint80 phase = roundId >> 64;
        if (nextAt == 0 && phase != feed.phaseId()) {
            (, nextAt) = _round(feed, ((phase + 1) << 64) | 1);
        }
        return nextAt != 0 && nextAt >= from;
    }

    function _round(IAggregatorV3 feed, uint80 id) private view returns (int256, uint256) {
        try feed.getRoundData(id) returns (
            uint80, int256 answer, uint256, uint256 updatedAt, uint80
        ) {
            return (answer, updatedAt);
        } catch {
            return (0, 0);
        }
    }

    function _usd(int256 a, int256 b) private pure returns (bool) {
        return SignedMath.abs(a - b) <= P.REPORT_TOLERANCE_USDG;
    }

    function _usd(uint256 a, uint256 b) private pure returns (bool) {
        return _usd(int256(a), int256(b));
    }

    function _size(uint256 a, uint256 b, uint256 lot) private pure returns (bool) {
        return SignedMath.abs(int256(a) - int256(b)) <= lot;
    }
}
