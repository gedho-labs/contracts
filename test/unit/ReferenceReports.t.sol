// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {Fill, Report, ReportKind} from "../../src/types/GedhoTypes.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {ReferenceReports} from "../reference/ReferenceReports.sol";

contract ReferenceReportsTest is Test {
    uint80 internal constant PHASE = 1 << 64;
    uint256 internal constant LOT = 0.0001e18;

    /// @dev Two equal reports with one fill.
    function _pair() private pure returns (Report memory a, Report memory b) {
        (a, b) = (_report(), _report());
    }

    function _report() private pure returns (Report memory r) {
        r.kind = ReportKind.Execution;
        r.number = 7;
        r.time = 1_796_000_700;
        r.funding = 1e6;
        r.shortSize = 4e18;
        r.cash = 10_000e6;
        r.depositsCredited = 3000e6;
        r.withdrawalsExecuted = 10e6;
        r.liquidated = true;
        r.liquidatedSize = 1e18;
        r.liquidatedNotional = 1600e6;
        r.liquidationRoundId = PHASE | 3;
        r.fills = new Fill[](1);
        r.fills[0] = Fill(5, 2e18, 3200e6, PHASE | 2, true);
    }

    function _assertSame(Report memory a, Report memory b, bool same) private pure {
        assertEq(ReferenceReports.matches(a, b, LOT), same);
        assertEq(ReferenceReports.matches(b, a, LOT), same);
    }

    function test_equalReportsMatch() public pure {
        (Report memory a, Report memory b) = _pair();
        _assertSame(a, b, true);
    }

    /// @dev Every value within its tolerance matches, and one step more does not.
    function test_tolerances() public pure {
        for (uint256 i; i < 9; ++i) {
            (Report memory a, Report memory b) = _pair();
            uint256 tolerance = i < 6 ? 0.01e6 : 0.0001e18;
            _add(b, i, tolerance);
            _assertSame(a, b, true);
            _add(b, i, 1);
            _assertSame(a, b, false);
        }
    }

    function _add(Report memory r, uint256 i, uint256 x) private pure {
        if (i == 0) r.funding += int256(x);
        else if (i == 1) r.cash += int256(x);
        else if (i == 2) r.depositsCredited += x;
        else if (i == 3) r.withdrawalsExecuted += x;
        else if (i == 4) r.liquidatedNotional += x;
        else if (i == 5) r.fills[0].notional += x;
        else if (i == 6) r.shortSize += x;
        else if (i == 7) r.liquidatedSize += x;
        else r.fills[0].size += x;
    }

    function test_valuesThatMustBeEqual() public pure {
        for (uint256 i; i < 9; ++i) {
            (Report memory a, Report memory b) = _pair();
            if (i == 0) b.kind = ReportKind.Hourly;
            else if (i == 1) ++b.number;
            else if (i == 2) ++b.time;
            else if (i == 3) b.liquidated = false;
            else if (i == 4) ++b.liquidationRoundId;
            else if (i == 5) ++b.fills[0].commandId;
            else if (i == 6) ++b.fills[0].priceRoundId;
            else if (i == 7) b.fills[0].done = false;
            else b.fills = new Fill[](0);
            _assertSame(a, b, false);
        }
    }

    /// @dev The same values are used, whoever sent the larger ones.
    function test_usedValues() public pure {
        for (uint256 order; order < 2; ++order) {
            (Report memory a, Report memory b) = _pair();
            for (uint256 i; i < 9; ++i) {
                _add(order == 0 ? b : a, i, 1);
            }
            bool[] memory opens = new bool[](1);
            Report memory r = ReferenceReports.merge(a, b, opens);
            assertEq(r.funding, 1e6);
            assertEq(r.cash, 10_000e6);
            assertEq(r.depositsCredited, 3000e6);
            assertEq(r.withdrawalsExecuted, 10e6);
            assertEq(r.liquidatedNotional, 1600e6 + 1);
            assertEq(r.fills[0].notional, 3200e6 + 1, "closing");
            assertEq(r.fills[0].size, 2e18);
            assertEq(r.shortSize, 4e18 + 1);
            assertEq(r.liquidatedSize, 1e18 + 1);

            (a, b) = _pair();
            (order == 0 ? b : a).fills[0].notional += 1;
            opens[0] = true;
            assertEq(ReferenceReports.merge(a, b, opens).fills[0].notional, 3200e6, "opening");
        }
    }

    /// @dev Rounds 1 to 3 of phase 1 at minutes 0, 10 and 20, then phase 2 at minute 30.
    function test_roundInForce() public {
        uint256 t = 1_796_000_400;
        vm.warp(t);
        MockOracle feed = new MockOracle(1600e8);
        feed.pushAt(1610e8, t + 10 minutes);
        feed.pushAt(1620e8, t + 20 minutes);
        vm.warp(t + 30 minutes);
        feed.startPhase(1630e8);
        vm.warp(t + 1 hours);

        assertTrue(_in(feed, PHASE | 2, t + 10 minutes, t + 15 minutes));
        assertTrue(_in(feed, PHASE | 1, t + 10 minutes, t + 15 minutes), "ended at the start");
        assertFalse(_in(feed, PHASE | 1, t + 10 minutes + 1, t + 15 minutes), "ended before");
        assertFalse(_in(feed, PHASE | 3, t + 10 minutes, t + 20 minutes - 1), "began later");
        assertTrue(_in(feed, PHASE | 3, t + 25 minutes, t + 30 minutes), "last of its phase");
        assertFalse(_in(feed, PHASE | 3, t + 31 minutes, t + 40 minutes), "frozen old phase");
        assertTrue(_in(feed, 2 * PHASE | 1, t + 50 minutes, t + 1 hours), "latest");
        assertFalse(_in(feed, 2 * PHASE | 2, t, t + 1 hours), "does not exist");
        assertFalse(_in(feed, 1, t, t + 1 hours), "no such phase");
        feed.push(0);
        assertFalse(_in(feed, 2 * PHASE | 2, t, t + 1 hours), "bad answer");
    }

    function _in(MockOracle feed, uint80 id, uint256 from, uint256 to) private view returns (bool) {
        return ReferenceReports.inForce(feed, id, from, to);
    }
}
