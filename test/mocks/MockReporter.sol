// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {Fill, Report, ReportKind} from "../../src/types/GedhoTypes.sol";
import {MockLighter} from "./MockLighter.sol";

/// @notice Reads the accounts of one owner at MockLighter into a report. The test can make it wrong.
/// A forced closing gets the latest Chainlink round, so read it before the price moves.
contract MockReporter {
    /// @dev Added to the true values. Zero changes nothing.
    struct Distortion {
        int256 number;
        int256 time;
        int256 funding;
        int256 shortSize;
        int256 cash;
        int256 depositsCredited;
        int256 withdrawalsExecuted;
        bool flipLiquidated;
        int256 liquidatedSize;
        int256 liquidatedNotional;
        int256 liquidationRoundId;
        /// @dev For every fill.
        int256 fillCommandId;
        int256 fillSize;
        int256 fillNotional;
        int256 fillRoundId;
        bool flipDone;
        bool dropFills;
    }

    MockLighter private immutable LIGHTER;
    IAggregatorV3 private immutable FEED;
    address private immutable OWNER;

    Distortion private _distortion;
    /// @dev Size and value that Lighter took by itself and an accepted report already had.
    uint256 private _knownSize;
    uint256 private _knownNotional;

    constructor(MockLighter lighter, IAggregatorV3 feed, address owner) {
        LIGHTER = lighter;
        FEED = feed;
        OWNER = owner;
    }

    function distort(Distortion calldata distortion) external {
        _distortion = distortion;
    }

    /// @notice What Lighter shows now. An hourly report must be read exactly on the hour.
    function read(ReportKind kind, uint64 number, Fill[] calldata fills)
        external
        view
        returns (Report memory r)
    {
        require((kind == ReportKind.Hourly) == (block.timestamp % 1 hours == 0), "moment");
        r = _truth(kind, number, fills);
        _distort(r);
    }

    /// @notice What was read now is accepted later, so a forced closing until now is not reported again.
    /// Only true values are remembered.
    function accepted() external {
        (_knownSize, _knownNotional) = _forced();
    }

    function submit(IReportOracle oracle, Report calldata report) external {
        oracle.submit(report);
    }

    function _truth(ReportKind kind, uint64 number, Fill[] calldata fills)
        private
        view
        returns (Report memory r)
    {
        r.kind = kind;
        r.number = number;
        r.time = uint64(block.timestamp);
        r.fills = fills;
        uint48[] memory accounts = LIGHTER.accountsOf(OWNER);
        int256 position;
        for (uint256 i; i < accounts.length; ++i) {
            MockLighter.Account memory a = LIGHTER.account(accounts[i]);
            position += a.position;
            r.cash += a.cash;
            if (kind == ReportKind.Hourly) {
                r.funding += LIGHTER.fundingAt(accounts[i], block.timestamp);
            }
        }
        require(position <= 0, "long");
        r.shortSize = uint256(-position) * 1e14;
        r.depositsCredited = LIGHTER.depositsCredited(OWNER);
        r.withdrawalsExecuted = LIGHTER.withdrawalsExecuted(OWNER);
        (uint256 size, uint256 notional) = _forced();
        if (size > _knownSize) {
            r.liquidated = true;
            r.liquidatedSize = size - _knownSize;
            r.liquidatedNotional = notional - _knownNotional;
            (r.liquidationRoundId,,,,) = FEED.latestRoundData();
        }
    }

    function _forced() private view returns (uint256 size, uint256 notional) {
        uint48[] memory accounts = LIGHTER.accountsOf(OWNER);
        for (uint256 i; i < accounts.length; ++i) {
            MockLighter.Account memory a = LIGHTER.account(accounts[i]);
            size += a.liquidatedSize * 1e14;
            notional += a.liquidatedNotional;
        }
    }

    function _distort(Report memory r) private view {
        Distortion memory d = _distortion;
        r.number = uint64(_add(r.number, d.number));
        r.time = uint64(_add(r.time, d.time));
        r.funding += d.funding;
        r.shortSize = _add(r.shortSize, d.shortSize);
        r.cash += d.cash;
        r.depositsCredited = _add(r.depositsCredited, d.depositsCredited);
        r.withdrawalsExecuted = _add(r.withdrawalsExecuted, d.withdrawalsExecuted);
        if (d.flipLiquidated) r.liquidated = !r.liquidated;
        r.liquidatedSize = _add(r.liquidatedSize, d.liquidatedSize);
        r.liquidatedNotional = _add(r.liquidatedNotional, d.liquidatedNotional);
        r.liquidationRoundId = uint80(_add(r.liquidationRoundId, d.liquidationRoundId));
        if (d.dropFills) r.fills = new Fill[](0);
        for (uint256 i; i < r.fills.length; ++i) {
            Fill memory f = r.fills[i];
            f.commandId = _add(f.commandId, d.fillCommandId);
            f.size = _add(f.size, d.fillSize);
            f.notional = _add(f.notional, d.fillNotional);
            f.priceRoundId = uint80(_add(f.priceRoundId, d.fillRoundId));
            if (d.flipDone) f.done = !f.done;
        }
    }

    function _add(uint256 x, int256 y) private pure returns (uint256) {
        return uint256(int256(x) + y);
    }
}
