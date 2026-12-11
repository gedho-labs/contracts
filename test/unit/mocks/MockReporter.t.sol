// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IReportOracle} from "../../../src/interfaces/IReportOracle.sol";
import {Fill, Report, ReportKind} from "../../../src/types/GedhoTypes.sol";
import {MockOracle} from "../../mocks/MockOracle.sol";
import {MockReporter} from "../../mocks/MockReporter.sol";
import {LighterSetup} from "./LighterSetup.sol";

contract MockReporterTest is LighterSetup {
    MockOracle internal feed;
    MockReporter internal first;
    MockReporter internal second;

    function setUp() public override {
        super.setUp();
        feed = new MockOracle(1600e8);
        first = new MockReporter(lighter, feed, address(this));
        second = new MockReporter(lighter, feed, address(this));
        lighter.trade(account, true, 6000, PRICE);
    }

    function _hourly(MockReporter reporter) private view returns (Report memory) {
        return reporter.read(ReportKind.Hourly, 1, new Fill[](0));
    }

    function _hash(Report memory r) private pure returns (bytes32) {
        return keccak256(abi.encode(r));
    }

    function test_hourlyReportShowsTheAccount() public {
        lighter.settleFunding(0.01e8);
        Report memory r = _hourly(first);
        assertEq(uint8(r.kind), uint8(ReportKind.Hourly));
        assertEq(r.number, 1);
        assertEq(r.time, vm.getBlockTimestamp());
        assertEq(r.funding, 0.006e6);
        assertEq(r.shortSize, 0.6e18);
        assertEq(r.cash, 500e6 + 960e6 + 0.006e6);
        assertEq(r.depositsCredited, 500e6);
        assertEq(r.withdrawalsExecuted, 0);
        assertFalse(r.liquidated);
    }

    function test_cashDoesNotMoveWithThePrice() public {
        int256 before = _hourly(first).cash;
        lighter.setPrice(200_000);
        assertEq(_hourly(first).cash, before);
    }

    function test_executionReportHasNoFunding() public {
        lighter.settleFunding(0.01e8);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        Report memory r = first.read(ReportKind.Execution, 1, new Fill[](0));
        assertEq(r.funding, 0);
        vm.expectRevert("moment");
        first.read(ReportKind.Hourly, 1, new Fill[](0));
    }

    function test_allAccountsOfTheOwnerAreAdded() public {
        lighter.setInitialMargin(account, 1000);
        uint48 sub = lighter.createSubaccount(address(this));
        Report memory before = _hourly(first);
        lighter.moveBetween(account, sub, 100e6);
        lighter.trade(sub, true, 500, PRICE);
        Report memory r = _hourly(first);
        assertEq(r.shortSize, before.shortSize + 0.05e18);
        assertEq(r.cash, before.cash + 80e6);
        assertEq(r.depositsCredited, before.depositsCredited);
    }

    function test_fundingOfAllAccountsIsAdded() public {
        lighter.setInitialMargin(account, 1000);
        uint48 sub = lighter.createSubaccount(address(this));
        lighter.moveBetween(account, sub, 100e6);
        lighter.trade(sub, true, 500, PRICE);
        lighter.settleFunding(0.01e8);
        assertEq(_hourly(first).funding, 0.006e6 + 0.0005e6);
    }

    function test_liquidationIsReportedOnce() public {
        lighter.deleverage(account, 1000, PRICE);
        Report memory r = _hourly(first);
        assertTrue(r.liquidated);
        assertEq(r.liquidatedSize, 0.1e18);
        assertEq(r.liquidatedNotional, 160e6);
        (uint80 round,,,,) = feed.latestRoundData();
        assertEq(r.liquidationRoundId, round);
        first.accepted();
        assertFalse(_hourly(first).liquidated);
        lighter.deleverage(account, 500, PRICE);
        assertEq(_hourly(first).liquidatedSize, 0.05e18);
    }

    /// @dev A lie about a forced closing does not hide the next one.
    function test_liesAreNotRemembered() public {
        MockReporter.Distortion memory d;
        d.liquidatedSize = 0.05e18;
        d.liquidatedNotional = 80e6;
        first.distort(d);
        lighter.deleverage(account, 1000, PRICE);
        assertEq(_hourly(first).liquidatedSize, 0.15e18);
        first.accepted();
        delete d;
        first.distort(d);
        lighter.deleverage(account, 400, PRICE);
        assertEq(_hourly(first).liquidatedSize, 0.04e18);
        assertEq(_hourly(first).liquidatedNotional, 64e6);
    }

    function test_forcedClosingOfASubaccountIsReported() public {
        lighter.setInitialMargin(account, 1000);
        uint48 sub = lighter.createSubaccount(address(this));
        lighter.moveBetween(account, sub, 100e6);
        lighter.trade(sub, true, 500, PRICE);
        lighter.deleverage(sub, 200, PRICE);
        lighter.deleverage(account, 100, PRICE);
        assertEq(_hourly(first).liquidatedSize, 0.03e18);
    }

    function test_twoReportersAgree() public {
        lighter.settleFunding(0.01e8);
        assertEq(_hash(_hourly(first)), _hash(_hourly(second)));
    }

    function test_eachValueCanBeMadeDifferent() public {
        MockReporter.Distortion memory none;
        for (uint256 i; i < 17; ++i) {
            MockReporter.Distortion memory d;
            if (i == 0) d.number = 1;
            else if (i == 1) d.time = -1;
            else if (i == 2) d.funding = -1;
            else if (i == 3) d.shortSize = 1;
            else if (i == 4) d.cash = -1;
            else if (i == 5) d.depositsCredited = 1;
            else if (i == 6) d.withdrawalsExecuted = 1;
            else if (i == 7) d.flipLiquidated = true;
            else if (i == 8) d.liquidatedSize = 1;
            else if (i == 9) d.liquidatedNotional = 1;
            else if (i == 10) d.liquidationRoundId = 1;
            else if (i == 11) d.fillCommandId = 1;
            else if (i == 12) d.fillSize = 1;
            else if (i == 13) d.fillNotional = 1;
            else if (i == 14) d.fillRoundId = 1;
            else if (i == 15) d.flipDone = true;
            else d.dropFills = true;

            Fill[] memory fills = new Fill[](1);
            fills[0] = Fill(1, 0.1e18, 160e6, 1, false);
            second.distort(d);
            bytes32 honest = _hash(first.read(ReportKind.Hourly, 1, fills));
            assertNotEq(_hash(second.read(ReportKind.Hourly, 1, fills)), honest);
            second.distort(none);
            assertEq(_hash(second.read(ReportKind.Hourly, 1, fills)), honest);
        }
    }

    function test_reporterSendsItsReport() public {
        address oracle = makeAddr("gedho.oracle");
        Report memory r = _hourly(first);
        vm.mockCall(oracle, abi.encodeCall(IReportOracle.submit, (r)), "");
        vm.expectCall(oracle, abi.encodeCall(IReportOracle.submit, (r)));
        first.submit(IReportOracle(oracle), r);
    }
}
