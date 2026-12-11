// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {
    Book,
    Command,
    CommandKind,
    Fill,
    HoldReason,
    Report,
    ReportKind,
    Status
} from "../../src/types/GedhoTypes.sol";
import {OracleSetup} from "./OracleSetup.sol";

/// @notice Each row of the checks of a report, within and outside its limit, and who may decide.
contract ReportOracleTest is OracleSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    // ---------------------------------------------------------------- number and time

    function test_reportsInOrder() public {
        vm.warp(HOUR + 20 minutes);
        _expectAccepted(_report(ReportKind.Execution, HOUR + 20 minutes));
        vm.warp(NEXT + 1 minutes);
        _expectAccepted(_hourly(NEXT));
        assertEq(oracle.lastHour(), NEXT);
        assertEq(oracle.lastTime(), NEXT);
    }

    function test_reportsOutOfOrder() public {
        vm.warp(NEXT + 2 hours);
        Report memory r = _hourly(NEXT);
        r.number = 2;
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.WrongNumber.selector, 1));
        _submit(operator, r);

        r = _hourly(NEXT + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.WrongTime.selector, NEXT));
        _submit(operator, r);

        r = _report(ReportKind.Execution, NEXT + 30 minutes);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.WrongTime.selector, NEXT));
        _submit(operator, r);

        r = _report(ReportKind.Execution, HOUR + 30 minutes);
        r.funding = 1;
        vm.expectRevert(IReportOracle.FundingOutsideHour.selector);
        _submit(operator, r);

        vm.warp(HOUR + 30 minutes);
        r = _hourly(NEXT);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.WrongTime.selector, NEXT));
        _submit(operator, r);
    }

    // ---------------------------------------------------------------- funding

    function test_fundingWithinTheHour() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        r.funding = -int256(_shortValue() / 10_001);
        _expect(r);
        _expectAccepted(r);
    }

    /// @dev Above 0.015% of the short, both ways.
    function test_fundingAboveTheHour() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        r.funding = int256(_shortValue() / 6000);
        _expect(r);
        _expectHeld(r, 1);
        r.funding = -r.funding;
        _expect(r);
        assertEq(oracle.limitsBroken(r), 1);
    }

    /// @dev 0.009% an hour stays below the hour and breaks the day in the seventh hour.
    function test_fundingOfADay() public {
        uint256 funding = _shortValue() * 9 / 100_000;
        for (uint64 i = 1; i <= 6; ++i) {
            vm.warp(HOUR + i * 1 hours + 1 minutes);
            Report memory r = _hourly(HOUR + i * 1 hours);
            r.funding = int256(funding);
            _expect(r);
            _expectAccepted(r);
        }
        vm.warp(HOUR + 7 hours + 1 minutes);
        Report memory last = _hourly(HOUR + 7 hours);
        last.funding = int256(funding);
        _expect(last);
        _expectHeld(last, 1 << 1);
        (int256 day,) = oracle.fundingWindows();
        assertApproxEqRel(day, 0.00054e18, 0.01e18);
    }

    // ---------------------------------------------------------------- short size

    function test_shortSize() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        uint256 tolerance = Math.max(terms.positionTolerance, r.shortSize * 20 / 10_000);
        r.shortSize += tolerance;
        assertEq(oracle.limitsBroken(r), 0);
        r.shortSize += 1;
        _expectHeld(r, 1 << 3);
        r.shortSize -= 2 * tolerance + 2;
        assertEq(oracle.limitsBroken(r), 1 << 3);
    }

    // ---------------------------------------------------------------- fills

    /// @dev The entry order of the round, filled at a price.
    function _entryFill(uint256 price) internal returns (Report memory r) {
        (uint256 commandId,,) = _begin(1000e6, 0);
        Command memory c = vault.command(commandId);
        vm.warp(HOUR + 30 minutes);
        r = _report(ReportKind.Execution, HOUR + 30 minutes);
        r.fills = new Fill[](1);
        r.fills[0] =
            Fill(commandId, c.size, Math.mulDiv(c.size, price, scale), _latestRound(), true);
        _expect(r);
    }

    function test_fillWithinOnePercent() public {
        Report memory r = _entryFill(PRICE * 99 / 100);
        _expectAccepted(r);
        assertEq(_entry().shortSize, r.fills[0].size);
        assertTrue(vault.command(r.fills[0].commandId).reported);
    }

    function test_fillAboveOnePercent() public {
        _expectHeld(_entryFill(PRICE * 98 / 100), 1 << 4);
    }

    function test_fillAboveTheCommand() public {
        Report memory r = _entryFill(PRICE);
        r.fills[0].size += lot;
        r.fills[0].notional = Math.mulDiv(r.fills[0].size, PRICE, scale);
        _expect(r);
        _expectHeld(r, 1 << 5);
    }

    /// @dev An order sent by the contract may differ by 5%.
    function test_contractOrderWithinFivePercent() public {
        Command memory c;
        c.kind = CommandKind.Guard;
        c.sentByContract = true;
        c.issuedAt = uint64(vm.getBlockTimestamp());
        c.size = vault.book().shortSize / 2 / lot * lot;
        uint256 commandId = vault.issueCommand(c);
        vm.warp(HOUR + 30 minutes);
        Report memory r = _report(ReportKind.Execution, HOUR + 30 minutes);
        r.fills = new Fill[](1);
        r.fills[0] = Fill(
            commandId, c.size, Math.mulDiv(c.size, PRICE * 105, scale * 100), _latestRound(), true
        );
        _expect(r);
        assertEq(oracle.limitsBroken(r), 0);
        r.fills[0].notional = Math.mulDiv(c.size, PRICE * 106, scale * 100);
        _expect(r);
        assertEq(oracle.limitsBroken(r), 1 << 4);
    }

    function test_fillsMustBeComplete() public {
        Report memory r = _entryFill(PRICE);
        Fill[] memory fills = r.fills;
        r.fills = new Fill[](0);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.BadFill.selector, fills[0].commandId));
        _submit(operator, r);

        r.fills = fills;
        r.fills[0].priceRoundId = _latestRound() + 1;
        vm.expectRevert(
            abi.encodeWithSelector(IReportOracle.BadPriceRound.selector, _latestRound() + 1)
        );
        _submit(operator, r);
    }

    // ---------------------------------------------------------------- cash

    /// @dev Within 0.5% of the short it is not booked; beyond it is held, both ways.
    function test_cash() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        uint256 tolerance = _shortValue() * 50 / 10_000;
        int256 expected = r.cash;
        r.cash = expected - int256(tolerance) + 1;
        assertEq(oracle.limitsBroken(r), 0);
        r.cash = expected + int256(tolerance) + 1e6;
        assertEq(oracle.limitsBroken(r), 1 << 6);
        r.cash = expected - int256(tolerance) - 1e6;
        _expectHeld(r, 1 << 6);
    }

    function test_cashWithinIsNotBooked() public {
        Book memory before = vault.book();
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        r.cash -= 20e6;
        _expectAccepted(r);
        assertEq(vault.book().collateral, before.collateral);
        assertEq(vault.book().adjustment, before.adjustment);
    }

    // ---------------------------------------------------------------- liquidation

    /// @dev The whole short closed at the latest price, and `loss` less cash than the books expect.
    function _liquidation(uint256 loss) internal returns (Report memory r) {
        vm.warp(HOUR + 30 minutes);
        r = _report(ReportKind.Execution, HOUR + 30 minutes);
        r.liquidated = true;
        r.liquidationRoundId = _latestRound();
        r.liquidatedSize = r.shortSize;
        r.liquidatedNotional = _shortValue();
        r.shortSize = 0;
        r.cash -= int256(r.liquidatedNotional + loss);
    }

    /// @dev At a margin of the books of 5% or less, the missing cash is a loss.
    function test_liquidationAtALowMargin() public {
        _setPrice(229_000);
        Report memory r = _liquidation(50e6);
        _expectAccepted(r);
        assertEq(vault.book().adjustment, -50e6);
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
    }

    /// @dev At a margin of 50% only a closing near Chainlink is believed, and without a loss.
    function test_liquidationAtAHighMargin() public {
        Report memory r = _liquidation(50e6);
        assertEq(oracle.limitsBroken(r), 1 << 6, "the loss is not explained");
        r.cash += 50e6;
        r.liquidatedNotional = _shortValue() * 102 / 100;
        r.cash -= int256(_shortValue() * 2 / 100);
        assertEq(oracle.limitsBroken(r), 1 << 7, "the price is not explained");
        r = _liquidation(0);
        _expectAccepted(r);
        assertEq(vault.book().adjustment, 0);
    }

    function test_liquidationOnlyWhenBothSayIt() public {
        uint256 size = vault.book().shortSize;
        Report memory r = _liquidation(0);
        _submit(operator, r);
        r.liquidated = false;
        r.liquidatedSize = 0;
        r.liquidatedNotional = 0;
        _submit(reporter, r);
        assertTrue(_held(HoldReason.REPORT_MISMATCH));
        assertEq(vault.book().shortSize, size);
    }

    // ---------------------------------------------------------------- two reporters

    function test_mismatchUntilReplaced() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        _submit(operator, r);
        Report memory other = _hourly(NEXT);
        other.cash += 0.02e6;
        _submit(reporter, other);
        assertTrue(_held(HoldReason.REPORT_MISMATCH));
        assertEq(oracle.lastNumber(), 0);

        other.cash = r.cash + 0.01e6;
        _submit(reporter, other);
        assertEq(oracle.lastNumber(), 1);
        assertEq(vault.holdReasons(), 0);
    }

    /// @dev A value no account can have only makes the reports differ.
    function test_extremeValueDiffers() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        Report memory bad = abi.decode(abi.encode(r), (Report));
        bad.depositsCredited = 2 ** 255;
        bad.funding = 0;
        _submit(operator, bad);
        _submit(reporter, r);
        assertTrue(_held(HoldReason.REPORT_MISMATCH));
        bad.depositsCredited = r.depositsCredited;
        bad.cash = type(int256).min;
        _submit(operator, bad);
        assertTrue(_held(HoldReason.REPORT_MISMATCH));
    }

    function test_whoReports() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        vm.expectRevert(IReportOracle.NotReporter.selector);
        _submit(stranger, r);
        vm.expectRevert(IReportOracle.NotReporter.selector);
        _submit(admin, r);
        vault.forceOperator(reporter, true);
        vm.expectRevert(IReportOracle.SameReporter.selector);
        _submit(reporter, r);
    }

    /// @dev The report of an operator that lost its role does not count.
    function test_revokedOperator() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        _submit(operator, r);
        vault.forceOperator(operator, false);
        _submit(reporter, r);
        assertEq(oracle.lastNumber(), 0);
    }

    // ---------------------------------------------------------------- status

    function test_reportsInAWindDown() public {
        vault.setBaseStatus(Status.WindDown);
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        _submit(operator, r);
    }

    /// @dev A report for the hour before does not end the lateness; that of the last hour does.
    function test_lateUntilTheLastHour() public {
        vm.warp(HOUR + 3 hours + 15 minutes);
        assertTrue(_held(HoldReason.REPORT_LATE));
        _both(_hourly(NEXT));
        assertTrue(_held(HoldReason.REPORT_LATE));
        _both(_hourly(NEXT + 1 hours));
        assertTrue(_held(HoldReason.REPORT_LATE));
        _both(_hourly(NEXT + 2 hours));
        assertEq(uint256(vault.status()), uint256(Status.Normal));
    }
}
