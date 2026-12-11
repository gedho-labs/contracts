// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {Book, Fill, HoldReason, Report, ReportKind, Status} from "../../src/types/GedhoTypes.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {ReferenceVault} from "../reference/ReferenceVault.sol";
import {Environment} from "./Environment.sol";

/// @notice Every check of a report has a case that passes and one that does not.
contract ReportsScenarioTest is Environment {
    uint256 internal constant HOUR = 1 << 0;
    uint256 internal constant DAY = 1 << 1;
    uint256 internal constant MONTH = 1 << 2;
    uint256 internal constant SHORT = 1 << 3;
    uint256 internal constant FILL_PRICE = 1 << 4;
    uint256 internal constant FILL_SIZE = 1 << 5;
    uint256 internal constant CASH = 1 << 6;
    uint256 internal constant FORCED = 1 << 7;

    function setUp() public override {
        super.setUp();
        _hour(0);
    }

    // ---------------------------------------------------------------- helpers

    function _adjustmentLots() private returns (uint256 id, uint256 lots) {
        (id, lots) = _adjustment();
        lots /= 1e14;
    }

    function _approve(uint64 fundingUntil) private {
        vault.approveExceptional(fundingUntil);
        vm.warp(vault.exceptionalReadyAt());
        _refresh();
    }

    function _cashTolerance() private view returns (int256) {
        return int256(_notional() * P.CASH_TOLERANCE_BPS / 10_000);
    }

    /// @dev Both reporters make the same mistake.
    function _bothWrong(MockReporter.Distortion memory d) private {
        operator.distort(d);
        second.distort(d);
    }

    function _bits(ReportKind kind, Fill[] memory fills) private view returns (uint256) {
        (Report memory a,) = _read(kind, fills);
        return vault.limitsBroken(a);
    }

    function _bits() private view returns (uint256) {
        return _bits(ReportKind.Execution, _fills());
    }

    function _assertOutcome(ReferenceVault.Outcome outcome, ReferenceVault.Outcome expected)
        private
        pure
    {
        assertEq(uint8(outcome), uint8(expected));
    }

    function _assertLimit(uint256 bits, ReportKind kind, Fill[] memory fills) private {
        assertEq(_bits(kind, fills), bits, "limits");
        _assertOutcome(_report(kind, fills), ReferenceVault.Outcome.Limit);
        assertTrue(vault.holdReasons() & HoldReason.REPORT_LIMIT != 0);
        _assertStatus(Status.Held);
    }

    /// @dev Value of the short, USDG.
    function _notional() private view returns (uint256) {
        return vault.book().shortSize * vault.chainlink() / market.valueScale();
    }

    /// @dev Funding of an hour as a distortion, so that it can be given exactly.
    function _hourWith(int256 funding) private {
        _nextHour(0);
        MockReporter.Distortion memory d;
        d.funding = funding;
        d.cash = funding;
        _bothWrong(d);
    }

    // ---------------------------------------------------------------- two kinds, one order

    function test_hourlyAndExecutionReportsShareOneOrder() public {
        uint64 number = vault.lastNumber();
        uint64 hour = vault.lastHour();
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        _hour(0.01e8);
        assertEq(vault.lastNumber(), number + 2);
        assertEq(vault.lastHour(), hour + 1 hours);
        assertGt(vault.fundingIndex(), 0);
    }

    function _assertRefused(ReportKind kind, MockReporter.Distortion memory d, string memory reason)
        private
    {
        _bothWrong(d);
        (Report memory a, Report memory b) = _read(kind, _fills());
        vm.expectRevert(abi.encodeWithSelector(ReferenceVault.BadReport.selector, reason));
        vault.receiveReports(a, b);
        MockReporter.Distortion memory none;
        _bothWrong(none);
    }

    function test_numberMustBeTheNext() public {
        _nextHour(0);
        MockReporter.Distortion memory d;
        d.number = 1;
        _assertRefused(ReportKind.Hourly, d, "number");
        d.number = -1;
        _assertRefused(ReportKind.Hourly, d, "number");
        _accept(ReportKind.Hourly, _fills());
    }

    function test_timeMustBeExactlyTheNextHour() public {
        _nextHour(0);
        MockReporter.Distortion memory d;
        d.time = 1 hours;
        _assertRefused(ReportKind.Hourly, d, "time");
        d.time = -1 hours;
        _assertRefused(ReportKind.Hourly, d, "time");
        d.time = -1;
        _assertRefused(ReportKind.Hourly, d, "time");
    }

    function test_hourCannotBeSkipped() public {
        _nextHour(0);
        _nextHour(0);
        MockReporter.Distortion memory none;
        _assertRefused(ReportKind.Hourly, none, "time");
        _wait(5 minutes);
        _assertRefused(ReportKind.Execution, none, "time");
    }

    function test_missedHoursAreCaughtUpInOrder() public {
        _silentHour();
        _silentHour();
        _silentHour();
        _assertHeld(HoldReason.REPORT_LATE);
        _catchUp();
        _assertStatus(Status.Normal);
    }

    function test_executionReportHasNoFundingAndNoFullHour() public {
        _wait(5 minutes);
        MockReporter.Distortion memory d;
        d.funding = 1;
        _assertRefused(ReportKind.Execution, d, "funding");
        d.funding = 0;
        d.time = 1;
        _assertRefused(ReportKind.Execution, d, "time");
    }

    /// @dev A report of the full hour is an hourly report. Otherwise that hour could never follow.
    function test_executionReportIsNeverOnTheHour() public {
        _nextHour(0);
        _wait(5 minutes);
        MockReporter.Distortion memory d;
        d.time = -5 minutes;
        _assertRefused(ReportKind.Execution, d, "funding");
    }

    // ---------------------------------------------------------------- two reporters

    function test_reportersDiffer() public {
        for (uint256 i; i < 7; ++i) {
            uint256 state = vm.snapshotState();
            MockReporter.Distortion memory d;
            if (i == 0) d.funding = 0.01e6 + 1;
            else if (i == 1) d.shortSize = 0.0001e18 + 1;
            else if (i == 2) d.cash = -0.01e6 - 1;
            else if (i == 3) d.depositsCredited = 0.01e6 + 1;
            else if (i == 4) d.withdrawalsExecuted = 0.01e6 + 1;
            else if (i == 5) d.liquidatedSize = 1e18;
            else d.liquidatedNotional = 0.01e6 + 1;
            second.distort(d);
            _nextHour(0);
            _assertOutcome(_report(ReportKind.Hourly, _fills()), ReferenceVault.Outcome.Mismatch);
            _assertHeld(HoldReason.REPORT_MISMATCH);

            MockReporter.Distortion memory none;
            second.distort(none);
            _accept(ReportKind.Hourly, _fills());
            _assertStatus(Status.Normal);
            vm.revertToState(state);
        }
    }

    /// @dev One report alone changes nothing. Each reporter can replace its own.
    function test_oneReporterAlone() public {
        _nextHour(0.01e8);
        MockReporter.Distortion memory d;
        d.cash = 5e6;
        operator.distort(d);
        (Report memory a, Report memory b) = _read(ReportKind.Hourly, _fills());
        uint64 number = vault.lastNumber();
        _assertOutcome(vault.submit(0, a), ReferenceVault.Outcome.Waiting);
        assertEq(vault.lastNumber(), number);
        _assertOutcome(vault.submit(1, b), ReferenceVault.Outcome.Mismatch);
        assertEq(vault.lastNumber(), number);
        _assertOutcome(vault.submit(0, b), ReferenceVault.Outcome.Accepted);
        assertEq(vault.lastNumber(), number + 1);
    }

    /// @dev Reports that match and break a limit are held for the limit only.
    function test_matchingReportsEndTheMismatch() public {
        MockReporter.Distortion memory d;
        d.cash = 1000e6;
        operator.distort(d);
        _nextHour(0);
        _report(ReportKind.Hourly, _fills());
        _assertHeld(HoldReason.REPORT_MISMATCH);
        second.distort(d);
        _report(ReportKind.Hourly, _fills());
        _assertHeld(HoldReason.REPORT_LIMIT);
    }

    function test_smallDifferencesAreAllowed() public {
        MockReporter.Distortion memory d;
        d.funding = 0.01e6;
        d.cash = -0.01e6;
        d.shortSize = 0.0001e18;
        second.distort(d);
        _nextHour(0.01e8);
        _report(ReportKind.Hourly, _fills());
        _assertStatus(Status.Normal);
        assertEq(vault.book().boxReceivable, lighter.fundingAt(account, vm.getBlockTimestamp()));
    }

    function test_onlyOneReporterSaysLiquidated() public {
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        d.flipLiquidated = true;
        d.liquidatedSize = 1e18;
        d.liquidationRoundId = int256(uint256(_round()));
        operator.distort(d);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        _assertOutcome(vault.receiveReports(a, b), ReferenceVault.Outcome.Mismatch);
        assertGt(vault.book().shortSize, 0);
    }

    // ---------------------------------------------------------------- late

    function test_lateAfter70Minutes() public {
        _wait(70 minutes);
        _assertStatus(Status.Normal);
        _wait(1);
        _assertHeld(HoldReason.REPORT_LATE);
    }

    /// @dev The hour counts, so a report in between or for an old hour does not help.
    function test_onlyTheNewestHourEndsTheHold() public {
        uint256 hour = vault.lastHour();
        _wait(50 minutes);
        _accept(ReportKind.Execution, _fills());
        vm.warp(hour + 70 minutes + 1);
        _assertHeld(HoldReason.REPORT_LATE);

        vm.warp(hour + 50 minutes + 1);
        _silentHour();
        _silentHour();
        _wait(11 minutes);
        _assertOutcome(_deliverOne(), ReferenceVault.Outcome.Accepted);
        _assertHeld(HoldReason.REPORT_LATE);
        _assertOutcome(_deliverOne(), ReferenceVault.Outcome.Accepted);
        _assertStatus(Status.Normal);
    }

    // ---------------------------------------------------------------- funding

    /// @dev 0.015% of the short in an hour.
    function test_fundingOfAnHour() public {
        int256 most = int256(_notional() * 15 / 100_000);
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            int256 sign = i == 0 ? int256(1) : -1;
            _hourWith(sign * most);
            assertEq(_bits(ReportKind.Hourly, _fills()), 0);
            _hourWith(sign * (most + 1));
            assertEq(_bits(ReportKind.Hourly, _fills()), HOUR);
            vm.revertToState(state);
        }
        _hourWith(most + 1);
        _assertLimit(HOUR, ReportKind.Hourly, _fills());
        assertEq(vault.fundingIndex(), 0);
    }

    /// @dev 0.005% in an hour. Twelve are 0.06%.
    function test_fundingOfADay() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            int256 perEth = i == 0 ? int256(0.081e8) : -0.081e8;
            for (uint256 j; j < 12; ++j) {
                _hour(perEth);
            }
            _nextHour(perEth);
            assertEq(_bits(ReportKind.Hourly, _fills()), DAY);
            _assertLimit(DAY, ReportKind.Hourly, _fills());
            vm.revertToState(state);
        }
    }

    function test_fundingOfTheOppositeSignCancels() public {
        for (uint256 j; j < 12; ++j) {
            _hour(0.081e8);
        }
        _refresh();
        for (uint256 j; j < 18; ++j) {
            _hour(-0.081e8);
        }
        _nextHour(-0.081e8);
        assertEq(_bits(ReportKind.Hourly, _fills()), DAY);
    }

    function test_windowForgetsAfterADay() public {
        for (uint256 j; j < 12; ++j) {
            _hour(0.081e8);
        }
        for (uint256 j; j < 12; ++j) {
            _hour(0);
        }
        _refresh();
        _hour(0.081e8);
    }

    /// @dev 0.002% in an hour. 600 are 1.2%.
    function test_fundingOfAMonth() public {
        _monthOf(0.0324e8);
    }

    function test_negativeFundingOfAMonth() public {
        _monthOf(-0.0324e8);
    }

    function _monthOf(int256 perEth) private {
        vm.pauseGasMetering();
        for (uint256 j; j < 600; ++j) {
            if (j % 24 == 0) _refresh();
            _hour(perEth);
        }
        uint256 state = vm.snapshotState();
        _nextHour(perEth);
        _assertLimit(MONTH, ReportKind.Hourly, _fills());
        vm.revertToState(state);
        // The first hour with funding leaves the window after 720 hours.
        for (uint256 j; j < 120; ++j) {
            if (j % 24 == 0) _refresh();
            _hour(0);
        }
        _refresh();
        _hour(perEth);
        _nextHour(2 * perEth);
        assertEq(_bits(ReportKind.Hourly, _fills()), MONTH);
    }

    /// @dev Without a short there is no funding at all.
    function test_fundingWithoutAShort() public {
        _loseShort();
        _hourWith(0);
        assertEq(_bits(ReportKind.Hourly, _fills()), 0);
        _hourWith(1);
        assertTrue(_bits(ReportKind.Hourly, _fills()) & HOUR != 0);
        _hourWith(-1);
        assertTrue(_bits(ReportKind.Hourly, _fills()) & HOUR != 0);
    }

    // ---------------------------------------------------------------- size of the short

    function test_shortSize() public {
        _wait(1 minutes);
        uint256 tolerance = vault.book().shortSize * P.POSITION_TOLERANCE_BPS / 10_000;
        assertGt(tolerance, terms.positionTolerance);
        MockReporter.Distortion memory d;
        for (int256 sign = -1; sign < 2; sign += 2) {
            d.shortSize = sign * int256(tolerance);
            _bothWrong(d);
            assertEq(_bits(), 0);
            d.shortSize = sign * (int256(tolerance) + 1);
            _bothWrong(d);
            assertEq(_bits(), SHORT);
        }
        _assertLimit(SHORT, ReportKind.Execution, _fills());
    }

    /// @dev A small short has a tolerance of 0.005 ETH.
    function test_smallShortSize() public {
        lighter.deleverage(account, vault.book().shortSize / 1e14 - 10_000, START_PRICE);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
        _wait(1 minutes);
        assertLt(vault.book().shortSize * P.POSITION_TOLERANCE_BPS / 10_000, 0.005e18);
        MockReporter.Distortion memory d;
        d.shortSize = 0.005e18;
        _bothWrong(d);
        assertEq(_bits(), 0);
        ++d.shortSize;
        _bothWrong(d);
        assertEq(_bits(), SHORT);
    }

    /// @dev Somebody with the API key trades without a permission of the vault.
    function test_tradeWithoutACommand() public {
        lighter.trade(account, false, 10_000, type(uint32).max);
        _wait(1 minutes);
        _assertLimit(SHORT | CASH, ReportKind.Execution, _fills());
    }

    /// @dev The order filled after its time was over.
    function test_fillAfterTheDeadline() public {
        (uint256 id,) = _adjustment();
        _wait(P.COMMAND_LIFETIME + 1);
        lighter.trade(account, false, 10_000, type(uint32).max);
        _assertLimit(SHORT | CASH, ReportKind.Execution, _fill(id, 0, 0, true));
    }

    // ---------------------------------------------------------------- fills

    /// @dev An adjustment fills completely at `price` in cents, seen from the Chainlink price.
    function _filledAt(uint256 bps, bool up) private returns (Fill[] memory fills, uint256 fair) {
        (uint256 id, uint256 lots) = _adjustmentLots();
        uint256 price = vault.chainlink() / 1e6;
        fair = price;
        // The last cent inside of the tolerance.
        price = up ? price * (10_000 + bps) / 10_000 : (price * (10_000 - bps) + 9999) / 10_000;
        lighter.setBookPrice(uint32(price));
        _trade(id, ALL);
        _wait(1 minutes);
        fills = _fill(id, lots, lots * price, true);
    }

    function test_fillPriceOfAnOperatorCommand() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            (Fill[] memory fills,) = _filledAt(100, i == 0);
            assertEq(_bits(ReportKind.Execution, fills), 0);
            // One cent of the price further.
            uint256 lots = fills[0].size / 1e14;
            if (i == 0) fills[0].notional += lots;
            else fills[0].notional -= lots;
            assertEq(_bits(ReportKind.Execution, fills) & FILL_PRICE, FILL_PRICE);
            vm.revertToState(state);
        }
    }

    function test_badFillPriceHoldsTheReport() public {
        (Fill[] memory fills, uint256 fair) = _filledAt(100, true);
        fills[0].notional = fills[0].size / 1e14 * (fair * 102 / 100);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, fills);
        _assertOutcome(vault.receiveReports(a, b), ReferenceVault.Outcome.Limit);
        assertTrue(vault.holdReasons() & HoldReason.REPORT_LIMIT != 0);
    }

    /// @dev The order is limited to 5% above, so a worse price can only be a lie.
    function test_fillPriceOfAContractCommand() public {
        _silentHour();
        _silentHour();
        _wait(1);
        uint32 price = _raiseEth(terms.guardRiseBps);
        uint256 id = vault.guard(0);
        _send(id);
        lighter.setBookPrice(uint32(uint256(price) * 105 / 100));
        lighter.processAll();
        uint256 lots = _lastOrder().size;
        assertEq(lots * 1e14, vault.command(id).size);
        _catchUp();
        _wait(1 minutes);
        Fill[] memory fills = _fill(id, lots, _lastOrder().notional, true);
        assertEq(_bits(ReportKind.Execution, fills), 0);
        fills[0].notional += lots;
        assertEq(_bits(ReportKind.Execution, fills) & FILL_PRICE, FILL_PRICE);
    }

    /// @dev Each part is compared with the price, so a good part cannot pay for a bad one.
    function test_priceOfEachPart() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        uint256 half = lots / 2;
        uint256 price = vault.chainlink() / 1e6;
        lighter.setBookPrice(uint32(price * 9920 / 10_000));
        (, uint256 first) = _trade(id, half);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, half, first, false));
        uint256 bad = half * (price * 10_160 / 10_000);
        _wait(1 minutes);
        uint256 bits = _bits(ReportKind.Execution, _fill(id, 2 * half, first + bad, false));
        assertEq(bits & FILL_PRICE, FILL_PRICE, "0.4% on average, 1.6% for the part");
    }

    /// @dev The fill is compared with the price of its time, not of the report.
    function test_priceOfTheTimeOfTheFill() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = _trade(id, ALL);
        Fill[] memory fills = _fill(id, lots, notional, true);
        _wait(5 minutes);
        _setEth(220_000);
        _accept(ReportKind.Execution, fills);
    }

    /// @dev The round must have been the price while the command was open.
    function test_roundBeforeTheCommand() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = _trade(id, ALL);
        _wait(1 minutes);
        Fill[] memory fills = _fill(id, lots, notional, true);
        --fills[0].priceRoundId; // over before the command began
        _assertBadFill(fills, "price round");
    }

    function test_smallFillMayBeTwoCentsOff() public {
        (uint256 id,) = _adjustment();
        uint256 fair = vault.chainlink() / 1e6;
        _wait(1 minutes);
        assertEq(_bits(ReportKind.Execution, _fill(id, 1, fair + 0.02e6, false)) & FILL_PRICE, 0);
        assertEq(
            _bits(ReportKind.Execution, _fill(id, 1, fair + 0.02e6 + 1, false)) & FILL_PRICE,
            FILL_PRICE
        );
    }

    function test_fillSize() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = lighter.trade(account, false, lots + 1, type(uint32).max);
        _wait(1 minutes);
        _assertLimit(FILL_SIZE, ReportKind.Execution, _fill(id, lots + 1, notional, true));
    }

    /// @dev A command that closes everything may fill more than it knew.
    function test_wholePositionMayFillMore() public {
        (uint256 id,) = _adjustment();
        lighter.trade(account, true, 100, 1); // a short nobody reported yet
        uint256 closing = vault.closeAll();
        _send(closing);
        lighter.processAll();
        uint256 lots = _lastOrder().size;
        assertEq(lots * 1e14, vault.command(closing).size + 0.01e18);
        _wait(1 minutes);
        Fill[] memory fills = new Fill[](2);
        fills[0] = _fill(id, 0, 0, true)[0];
        fills[1] = _fill(closing, lots, _lastOrder().notional, true)[0];
        // Larger than its size is fine, more than the short of the books is not.
        assertEq(_bits(ReportKind.Execution, fills), FILL_SIZE);
        fills[1].size -= 0.01e18;
        assertEq(_bits(ReportKind.Execution, fills) & FILL_SIZE, 0);
    }

    /// @dev Both fit the books: the fill of the opening and the larger closing.
    function test_wholePositionClosesAnUnreportedOpening() public {
        _loseShort();
        uint256 id = vault.startReopen();
        _sell(id, vault.command(id).assetLimit);
        _depositCollateral();
        lighter.processAll();
        (uint256 opened, uint256 openedFor) = _trade(id, ALL);
        uint256 closing = vault.closeAll();
        assertEq(vault.command(closing).size, 0);
        _send(closing);
        lighter.processAll();
        assertEq(_lastOrder().size, opened);
        _wait(1 minutes);
        Fill[] memory fills = new Fill[](2);
        fills[0] = _fill(id, opened, openedFor, true)[0];
        fills[1] = _fill(closing, opened, _lastOrder().notional, true)[0];
        assertEq(_bits(ReportKind.Execution, fills), 0);
        _accept(ReportKind.Execution, fills);
        assertEq(vault.book().shortSize, 0);
    }

    /// @dev The short grows in the report, so the tolerance is taken from what it grows to.
    function test_baseOfTheTolerancesAfterAnOpening() public {
        _loseShort();
        uint256 id = vault.startReopen();
        _sell(id, vault.command(id).assetLimit);
        _depositCollateral();
        lighter.processAll();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _wait(1 minutes);
        Fill[] memory fills = _fill(id, lots, notional, true);
        (Report memory r,) = _read(ReportKind.Execution, fills);
        (,, uint256 base) = vault.simulate(r);
        assertEq(base, lots * 1e14 * vault.chainlink() / market.valueScale());
    }

    function _assertBadFill(Fill[] memory fills, string memory reason) private {
        (Report memory a, Report memory b) = _read(ReportKind.Execution, fills);
        vm.expectRevert(abi.encodeWithSelector(ReferenceVault.BadReport.selector, reason));
        vault.receiveReports(a, b);
    }

    function test_badFills() public {
        (uint256 id,) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, 4000);
        _wait(1 minutes);
        _assertBadFill(_fills(), "fill"); // missing
        _assertBadFill(_fill(id + 1, lots, notional, false), "fill"); // unknown
        _assertBadFill(_fill(id, lots, notional, true), "fill"); // done too early
        Fill[] memory twice = new Fill[](2);
        twice[0] = _fill(id, lots, notional, false)[0];
        twice[1] = twice[0];
        _assertBadFill(twice, "fill");
        Fill[] memory wrongRound = _fill(id, lots, notional, false);
        ++wrongRound[0].priceRoundId;
        _assertBadFill(wrongRound, "price round");

        _accept(ReportKind.Execution, _fill(id, lots, notional, false));
        _wait(1 minutes);
        _assertBadFill(_fill(id, lots - 2, notional, false), "fill"); // smaller than before
        _assertBadFill(_fill(id, lots, notional + 0.01e6 + 1, false), "fill"); // only the value
        _assertBadFill(_fill(id, lots, notional - 0.01e6 - 1, false), "fill");
        _wait(P.COMMAND_LIFETIME);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        vault.finishCommand(id, false);
        assertEq(vault.openCommands(), 0);
    }

    /// @dev A cent without a size counts as equal, and is not booked.
    function test_centWithoutASizeIsNotBooked() public {
        (uint256 id,) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, 4000);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, false));
        int256 before = vault.book().shortNotional;
        _wait(1 minutes);
        Fill[] memory fills = _fill(id, lots, notional + 0.01e6, false);
        (Report memory r,) = _read(ReportKind.Execution, fills);
        (, int256 cash,) = vault.simulate(r);
        assertEq(cash, r.cash);
        _accept(ReportKind.Execution, fills);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional - 0.01e6, false));
        assertEq(vault.book().shortNotional, before);
        assertEq(vault.command(id).filledNotional, notional);
    }

    /// @dev Done is also fine before the deadline when nothing is left.
    function test_fullCommandIsDoneEarly() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = _trade(id, ALL);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        assertTrue(vault.command(id).reported);
    }

    /// @dev A command that began after the moment of a report is not in it.
    function test_lateReportLeavesOutLaterCommands() public {
        _silentHour();
        _raiseEth(terms.adjustRiseBps);
        _wait(10 minutes);
        vault.startAdjustment();
        _catchUp();
        assertEq(vault.openCommands(), 1);
    }

    function test_operatorCommandsComeFirst() public {
        _silentHour();
        _silentHour();
        _wait(1);
        _raiseEth(terms.guardRiseBps);
        uint256 first = vault.startAdjustment();
        uint256 later = vault.guard(0);
        _catchUp();
        _wait(1 minutes);
        Fill[] memory fills = new Fill[](2);
        fills[0] = _fill(later, 0, 0, false)[0];
        fills[1] = _fill(first, 0, 0, false)[0];
        _assertBadFill(fills, "fill");
        (fills[0], fills[1]) = (fills[1], fills[0]);
        _accept(ReportKind.Execution, fills);
    }

    // ---------------------------------------------------------------- cash

    function test_cash() public {
        _wait(1 minutes);
        int256 tolerance = int256(_notional() * P.CASH_TOLERANCE_BPS / 10_000);
        MockReporter.Distortion memory d;
        for (int256 sign = -1; sign < 2; sign += 2) {
            d.cash = sign * tolerance;
            _bothWrong(d);
            assertEq(_bits(), 0);
            d.cash = sign * (tolerance + 1);
            _bothWrong(d);
            assertEq(_bits(), CASH);
        }
        _assertLimit(CASH, ReportKind.Execution, _fills());
    }

    /// @dev A difference inside the tolerance is not booked, so it cannot add up.
    function test_toleratedCashIsNotBooked() public {
        int256 before = vault.nav();
        MockReporter.Distortion memory d;
        d.cash = -10e6;
        _bothWrong(d);
        for (uint256 i; i < 3; ++i) {
            _nextHour(0);
            _report(ReportKind.Hourly, _fills());
            assertEq(vault.nav(), before);
        }
    }

    function test_cashDoesNotDependOnThePrice() public {
        _setEth(190_000);
        _wait(1 minutes);
        assertEq(_bits(), 0);
        lighter.setPrice(180_000); // Lighter and Chainlink disagree
        assertEq(_bits(), 0);
    }

    /// @dev Without a short the cash is compared with two thirds of the value, with one dollar at least.
    function test_cashWithoutAShort() public {
        _loseShort();
        _wait(1 minutes);
        int256 tolerance = vault.nav() * 2 / 3 * int256(P.CASH_TOLERANCE_BPS) / 10_000;
        assertGt(tolerance, 30e6);
        MockReporter.Distortion memory d;
        d.cash = tolerance;
        _bothWrong(d);
        assertEq(_bits(), 0);
        ++d.cash;
        _bothWrong(d);
        assertEq(_bits(), CASH);
    }

    function test_cashOfASmallShort() public {
        lighter.deleverage(account, vault.book().shortSize / 1e14 - 100, START_PRICE);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
        _wait(1 minutes);
        assertLt(_cashTolerance(), 1e6);
        MockReporter.Distortion memory d;
        d.cash = 1e6;
        _bothWrong(d);
        assertEq(_bits(), 0);
        ++d.cash;
        _bothWrong(d);
        assertEq(_bits(), CASH);
    }

    function test_moneyOnItsWay() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = _trade(id, ALL);
        _sell(id, lots * 1e14);
        _depositCollateral();
        _finish(id, lots, notional);
        _wait(1 minutes);
        assertEq(_bits(), 0, "deposit is not processed");
        lighter.processAll();
        assertEq(_bits(), 0, "deposit is processed");

        lighter.withdraw(account, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 500e6);
        lighter.processAll();
        assertEq(_bits(), 0, "withdrawal is executed");
        lighter.finishWithdrawals(address(this));
        lighter.withdrawPendingBalance(address(this), P.LIGHTER_ASSET_USDG, 500e6);
        vault.receivedCapital(500e6);
        assertEq(_bits(), 0, "withdrawal is here");
        _accept(ReportKind.Execution, _fills());
    }

    /// @dev A deposit that went to the wrong place is missing.
    function test_depositOfTheOtherRouteIsMissing() public {
        (uint256 id, uint256 lots) = _adjustmentLots();
        (, uint256 notional) = _trade(id, ALL);
        _sell(id, lots * 1e14);
        uint256 amount = vault.depositedCollateral();
        lighter.deposit(address(this), P.LIGHTER_ASSET_USDG, 1, amount);
        lighter.processAll();
        _wait(1 minutes);
        assertEq(_bits(ReportKind.Execution, _fill(id, lots, notional, true)), CASH);
    }

    function test_refusedWithdrawalChangesNothing() public {
        lighter.withdraw(account, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 100_000e6);
        lighter.processAll();
        _wait(1 minutes);
        assertEq(_bits(), 0);
    }

    function test_giftsAndSubaccountsChangeNothing() public {
        usdg.mint(address(this), 1000e6);
        lighter.gift(account, 1000e6);
        uint48 sub = lighter.createSubaccount(address(this));
        lighter.moveBetween(account, sub, 500e6);
        _wait(1 minutes);
        assertEq(_bits(), 0);
        MockReporter.Distortion memory d;
        d.depositsCredited = -1000e6;
        _bothWrong(d);
        assertEq(_bits(), CASH, "only because the gift is reported as credited");
    }

    // ---------------------------------------------------------------- forced closing

    function _believableLoss(int256 cash) private {
        uint32 price = _raiseEth(4400); // margin of about 4%
        assertLt(vault.marginRatio(), 0.05e18);
        lighter.deleverage(account, 10_000, price);
        MockReporter.Distortion memory d;
        d.cash = cash;
        _bothWrong(d);
        _wait(10 minutes);
    }

    function test_lossOfALiquidationIsBooked() public {
        _believableLoss(-100e6);
        int256 before = vault.nav();
        _report(ReportKind.Execution, _fills());
        assertEq(vault.book().adjustment, -100e6);
        assertApproxEqAbs(before - vault.nav(), 100e6, 1);
    }

    function test_liquidationCannotLeaveTooLittleCash() public {
        _believableLoss(-1000e6);
        _assertLimit(FORCED, ReportKind.Execution, _fills());
    }

    function test_liquidationCannotBringMoney() public {
        _believableLoss(0);
        uint256 tolerance = _notional() * P.CASH_TOLERANCE_BPS / 10_000;
        MockReporter.Distortion memory d;
        d.cash = int256(tolerance);
        _bothWrong(d);
        assertEq(_bits(), 0);
        ++d.cash;
        _bothWrong(d);
        _assertLimit(CASH, ReportKind.Execution, _fills());
    }

    /// @dev The margin is healthy, so a loss needs an exceptional report.
    function test_liquidationTheBooksDoNotExplain() public {
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        d.flipLiquidated = true;
        d.shortSize = -int256(vault.book().shortSize);
        d.liquidatedSize = int256(vault.book().shortSize);
        d.liquidationRoundId = int256(uint256(_round()));
        // All the cash is said to be gone.
        d.liquidatedNotional = lighter.account(account).cash;
        d.cash = -d.liquidatedNotional;
        _bothWrong(d);
        _assertLimit(FORCED, ReportKind.Execution, _fills());
        assertGt(vault.book().shortSize, 0);
    }

    /// @dev The margin of the books decides, 5% or less.
    function test_marginThatExplainsALoss() public {
        for (uint256 i; i < 2; ++i) {
            uint256 state = vm.snapshotState();
            uint32 price = _raiseEth(i == 0 ? 4290 : 4280); // 4.97% and 5.04%
            lighter.deleverage(account, 10_000, price);
            MockReporter.Distortion memory d;
            d.cash = -100e6;
            _bothWrong(d);
            _wait(10 minutes);
            assertEq(_bits(), i == 0 ? 0 : CASH);
            vm.revertToState(state);
        }
    }

    /// @dev Exactly 5% still explains a loss.
    function test_marginOfExactlyFivePercent() public {
        Report memory r;
        r.kind = ReportKind.Execution;
        r.liquidated = true;
        r.liquidatedSize = 1e18;
        r.liquidationRoundId = _round();
        for (uint256 i; i < 2; ++i) {
            ReferenceVault fresh = _newReference();
            Book memory b;
            b.asset = 10e18;
            b.shortSize = 10e18;
            b.shortNotional = 16_210e6;
            b.collateral = 810.5e6 + int256(i); // 5% of 16,210 USD
            fresh.begin(b, SUPPLY);
            r.depositsCredited = uint256(b.collateral);
            r.shortSize = 9e18;
            r.liquidatedNotional = 1621e6;
            r.cash = b.collateral + 16_210e6 - 1621e6 - 200e6;
            assertEq(fresh.limitsBroken(r), i == 0 ? 0 : CASH);
        }
    }

    /// @dev The margin is taken at the price of the closing, too.
    function test_marginIsJudgedAtItsTime() public {
        uint32 price = _raiseEth(4400);
        lighter.deleverage(account, 10_000, price);
        uint80 round = _round();
        _wait(5 minutes);
        _setEth(START_PRICE);
        _wait(5 minutes);
        MockReporter.Distortion memory d;
        d.cash = -100e6;
        _bothWrong(d);
        (Report memory a,) = _read(ReportKind.Execution, _fills());
        assertTrue(vault.limitsBroken(a) & CASH != 0, "at the price of the report");
        a.liquidationRoundId = round;
        assertEq(vault.limitsBroken(a), 0);
        _assertOutcome(vault.receiveReports(a, a), ReferenceVault.Outcome.Accepted);
        assertEq(vault.book().adjustment, -100e6, "and the loss is booked");
    }

    function test_deleveragingNeedsAFairPrice() public {
        lighter.deleverage(account, 10_000, 163_721);
        _wait(1 minutes);
        assertEq(_bits(), 0);
        MockReporter.Distortion memory d;
        d.liquidatedNotional = 0.01e6 + 1;
        _bothWrong(d);
        assertEq(_bits(), FORCED);
    }

    /// @dev With a healthy margin a missing part inside of the tolerance is not booked, and the
    /// tolerance counts in both directions.
    function test_healthyForcedClosingBooksNoLoss() public {
        lighter.deleverage(account, 10_000, START_PRICE);
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        for (int256 sign = -1; sign < 2; sign += 2) {
            d.cash = sign * (_cashTolerance() + 1);
            _bothWrong(d);
            assertEq(_bits(), CASH);
        }
        d.cash = -_cashTolerance();
        _bothWrong(d);
        int256 before = vault.nav();
        _assertOutcome(_report(ReportKind.Execution, _fills()), ReferenceVault.Outcome.Accepted);
        assertEq(vault.book().adjustment, 0);
        assertEq(vault.nav(), before);
    }

    function test_forcedClosingOfMoreThanTheShort() public {
        lighter.deleverage(account, 10_000, START_PRICE);
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        d.liquidatedSize = int256(vault.book().shortSize);
        _bothWrong(d);
        assertEq(_bits(), FORCED);
    }

    /// @dev The price when Lighter closed counts, not the price of the report.
    function test_forcedClosingIsJudgedAtItsTime() public {
        lighter.deleverage(account, 10_000, START_PRICE);
        uint80 round = _round();
        _wait(5 minutes);
        _setEth(180_000);
        _wait(5 minutes);
        (Report memory a,) = _read(ReportKind.Execution, _fills());
        assertTrue(vault.limitsBroken(a) & FORCED != 0, "at the price of the report");
        a.liquidationRoundId = round;
        assertEq(vault.limitsBroken(a), 0);
        _assertOutcome(vault.receiveReports(a, a), ReferenceVault.Outcome.Accepted);
    }

    function test_forcedClosingNeedsARoundSinceTheLastReport() public {
        _setEth(163_000);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        lighter.deleverage(account, 10_000, 163_000);
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        d.liquidationRoundId = -1;
        _assertRefused(ReportKind.Execution, d, "price round");
    }

    function test_forcedClosingNeedsAPriceOfItsTime() public {
        _raiseEth(5000);
        lighter.liquidate(account, 10_000, 243_150);
        _wait(1 minutes);
        MockReporter.Distortion memory d;
        d.liquidationRoundId = 1;
        _assertRefused(ReportKind.Execution, d, "price round");
        d.liquidationRoundId = 0;
        d.liquidatedSize = -1e18;
        _assertRefused(ReportKind.Execution, d, "price round");
    }

    // ---------------------------------------------------------------- exceptional reports

    /// @dev The books become equal to the report, so that the next reports pass again.
    function test_exceptionalReport() public {
        lighter.trade(account, false, 10_000, type(uint32).max);
        _wait(1 minutes);
        int256 before = vault.nav();
        _hold(ReportKind.Execution, _fills(), SHORT | CASH);
        _approveHeld();
        _assertHeld(HoldReason.POSITION);
        assertEq(vault.book().shortSize, _position());
        assertEq(vault.nav(), before, "the trade had a fair price");
        _hour(0);
    }

    /// @dev Somebody opened a short without a command.
    function test_exceptionalReportWithALargerShort() public {
        Book memory b = vault.book();
        lighter.trade(account, true, 1000, 1);
        _wait(1 minutes);
        int256 before = vault.nav();
        _hold(ReportKind.Execution, _fills(), SHORT | CASH);
        _approveHeld();
        assertEq(vault.book().shortSize, b.shortSize + 0.1e18);
        assertEq(vault.book().shortNotional, b.shortNotional + 162.1e6);
        assertEq(vault.book().collateral, b.collateral);
        assertEq(vault.nav(), before);
        _hour(0);
    }

    function _exceptionalCash(int256 change) private returns (int256 gained) {
        MockReporter.Distortion memory d;
        d.cash = change;
        _bothWrong(d);
        _wait(1 minutes);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        _assertOutcome(vault.receiveReports(a, b), ReferenceVault.Outcome.Limit);
        int256 before = vault.nav();
        _approve(0);
        vault.executeExceptional(a);
        gained = vault.nav() - before;
        _bothWrong(_honest());
    }

    function test_exceptionalLoss() public {
        assertEq(_exceptionalCash(-500e6), -500e6);
        assertEq(vault.book().adjustment, -500e6);
    }

    function test_exceptionalGain() public {
        int256 collateral = vault.book().collateral;
        assertEq(_exceptionalCash(500e6), 500e6);
        assertEq(vault.book().collateral, collateral + 500e6);
        assertEq(vault.book().adjustment, 0);
    }

    /// @dev A liquidation that the margin of the books does not explain.
    function test_exceptionalLiquidation() public {
        uint256 short = vault.book().shortSize;
        lighter.deleverage(account, short / 1e14, START_PRICE + 20_000);
        _wait(1 minutes);
        int256 before = vault.nav();
        _hold(ReportKind.Execution, _fills(), FORCED);
        _approveHeld();
        assertEq(before - vault.nav(), int256(short * 200 / 1e12));
        _assertBase(Status.NoShort);
        _hour(0);
    }

    /// @dev More than the books have short is cut to it.
    function test_exceptionalLiquidationOfMoreThanTheShort() public {
        lighter.trade(account, true, 1000, 1); // without a command
        uint256 all = _position();
        lighter.deleverage(account, all / 1e14, START_PRICE);
        assertGt(all, vault.book().shortSize);
        _wait(1 minutes);
        int256 before = vault.nav();
        _hold(ReportKind.Execution, _fills(), FORCED);
        _approveHeld();
        assertEq(vault.book().shortSize, 0);
        assertEq(vault.nav(), before);
        _hour(0);
    }

    /// @dev More fills than the books have short. They are cut, and the command keeps the full number.
    function test_exceptionalFillsAreCut() public {
        (uint256 id,) = _adjustmentLots();
        uint256 short = vault.book().shortSize;
        uint256 lots = short / 1e14;
        uint256 price = vault.chainlink() / 1e6;
        lighter.trade(account, false, lots, type(uint32).max);
        _wait(1 minutes);
        Fill[] memory fills = _fill(id, lots + 100, (lots + 100) * price, true);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, fills);
        _assertOutcome(vault.receiveReports(a, b), ReferenceVault.Outcome.Limit);
        _approve(0);
        vault.executeExceptional(a);
        assertEq(vault.book().shortSize, 0);
        assertEq(vault.command(id).filledSize, short + 0.01e18);
        _checkCash();
    }

    /// @dev An exceptional report with a short ends the time without one.
    function test_exceptionalReportBringsAShort() public {
        _loseShort();
        usdg.mint(address(this), 5000e6);
        lighter.gift(account, 5000e6);
        lighter.trade(account, true, 1000, 1);
        _wait(1 minutes);
        _hold(ReportKind.Execution, _fills(), SHORT | CASH);
        _refused();
        vault.openSeries();
        vault.approveExceptional(0);
        vm.warp(vault.exceptionalReadyAt());
        _refresh();
        _executeHeld();
        assertEq(vault.book().shortSize, 0.1e18);
        _assertBase(Status.Normal);
    }

    /// @dev Admin gives no numbers: both reporters must have sent exactly the same, and it must be held.
    function test_approvalNeedsEqualHeldReports() public {
        _refused();
        vault.approveExceptional(0);
        MockReporter.Distortion memory d;
        d.cash = -500e6;
        operator.distort(d);
        ++d.cash;
        second.distort(d);
        _wait(1 minutes);
        _assertLimit(CASH, ReportKind.Execution, _fills());
        _refused();
        vault.approveExceptional(0);
    }

    function test_approvalWaitsADay() public {
        MockReporter.Distortion memory d;
        d.cash = -500e6;
        _bothWrong(d);
        _wait(1 minutes);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        vault.receiveReports(a, b);
        _refused();
        vault.executeExceptional(a);
        vault.approveExceptional(0);
        _wait(P.EXCEPTIONAL_REPORT_DELAY - 1);
        _refresh();
        _refused();
        vault.executeExceptional(a);
        _wait(1);
        --a.cash;
        _refused();
        vault.executeExceptional(a); // another report
        ++a.cash;
        vault.executeExceptional(a);
        _refused();
        vault.executeExceptional(a); // once
    }

    function test_newReportCancelsTheApproval() public {
        MockReporter.Distortion memory d;
        d.cash = -500e6;
        _bothWrong(d);
        _wait(1 minutes);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        vault.receiveReports(a, b);
        vault.approveExceptional(0);
        vault.receiveReports(a, b);
        _wait(P.EXCEPTIONAL_REPORT_DELAY);
        _refresh();
        _refused();
        vault.executeExceptional(a);
    }

    function test_longestAllowance() public {
        MockReporter.Distortion memory d;
        d.cash = -500e6;
        _bothWrong(d);
        _wait(1 minutes);
        _assertLimit(CASH, ReportKind.Execution, _fills());
        uint64 most = uint64(vm.getBlockTimestamp() + 24 hours + 7 days);
        _refused();
        vault.approveExceptional(most + 1);
        vault.approveExceptional(most);
        assertEq(vault.allowanceUntil(), 0, "only when the report counts");
    }

    /// @dev Thirteen hours at 0.005%. The last one is held and approved. Reports of the next day wait.
    function _highFunding(uint64 allowance, int256 perEth) private {
        for (uint256 j; j < 12; ++j) {
            _hour(0.081e8);
        }
        _silentHour(0.081e8, _fills());
        _assertOutcome(_deliver(), ReferenceVault.Outcome.Limit);
        vault.approveExceptional(allowance == 0 ? 0 : uint64(vm.getBlockTimestamp()) + allowance);
        _refresh();
        for (uint256 j; j < 24; ++j) {
            _silentHour(perEth, _fills());
        }
        _refresh();
        _executeHeld();
    }

    /// @dev The sums of a day and a month begin again, so the next hour is not held for the old ones.
    function test_exceptionalReportStartsTheWindowsAgain() public {
        _highFunding(0, 0);
        assertEq(vault.fundingWindow(P.FUNDING_WINDOW_MONTH), 0);
        _catchUp();
        for (uint256 j; j < 12; ++j) {
            _hour(0.081e8);
        }
        _nextHour(0.081e8);
        assertEq(_bits(ReportKind.Hourly, _fills()), DAY);
    }

    /// @dev For a while the limits of a day and a month do not hold reports. Then they begin from zero.
    function test_fundingAllowance() public {
        _highFunding(48 hours, 0.081e8);
        _catchUp();
        for (uint256 j; j < 24; ++j) {
            _hour(0.081e8);
        }
        assertEq(vault.lastHour(), vault.allowanceUntil());
        assertEq(vault.fundingWindow(P.FUNDING_WINDOW_MONTH), 0);
        _refresh();
        for (uint256 j; j < 12; ++j) {
            _hour(0.081e8);
        }
        _nextHour(0.081e8);
        assertEq(_bits(ReportKind.Hourly, _fills()), DAY, "over");
    }

    function test_hourLimitStaysDuringAnAllowance() public {
        _highFunding(48 hours, 0);
        _catchUp();
        _nextHour(0.3e8);
        assertEq(_bits(ReportKind.Hourly, _fills()), HOUR);
    }

    /// @dev Zero lifts nothing, and takes nothing away.
    function test_laterApprovalKeepsTheAllowance() public {
        _highFunding(7 days, 0);
        _catchUp();
        uint64 until = vault.allowanceUntil();
        assertGt(until, vm.getBlockTimestamp() + 5 days);
        _exceptionalCash(-500e6);
        assertEq(vault.allowanceUntil(), until);
    }

    // ---------------------------------------------------------------- price

    function test_reportsWaitForAGoodPrice() public {
        _wait(25 hours + 1);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        a.time = b.time = uint64(vault.lastHour() + 30 minutes);
        vm.expectRevert(ReferenceVault.PriceStale.selector);
        vault.receiveReports(a, b);
        _refresh();
        _assertOutcome(vault.receiveReports(a, b), ReferenceVault.Outcome.Accepted);
    }
}
