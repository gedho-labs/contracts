// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @notice Which Chainlink rounds were the price at some moment.
library ChainlinkRounds {
    /// @notice The round was the price at some moment from `from` to `to`. A round without a successor
    /// is in force only when it is the latest; the first round of the next phase counts as a successor.
    function inForce(IAggregatorV3 feed, uint80 roundId, uint256 from, uint256 to)
        internal
        view
        returns (bool)
    {
        (int256 answer, uint256 updatedAt) = round(feed, roundId);
        if (answer <= 0 || updatedAt == 0 || updatedAt > to) return false;
        (uint80 latest,,,,) = feed.latestRoundData();
        if (roundId == latest) return true;
        (, uint256 nextAt) = round(feed, roundId + 1);
        uint80 phase = roundId >> 64;
        if (nextAt == 0 && phase != latest >> 64) {
            (, nextAt) = round(feed, ((phase + 1) << 64) | 1);
        }
        return nextAt != 0 && nextAt >= from;
    }

    /// @notice Answer and time of a round, zero for a round that does not exist.
    function round(IAggregatorV3 feed, uint80 roundId)
        internal
        view
        returns (int256 answer, uint256 updatedAt)
    {
        try feed.getRoundData(roundId) returns (uint80, int256 a, uint256, uint256 at, uint80) {
            return (a, at);
        } catch {}
    }
}
