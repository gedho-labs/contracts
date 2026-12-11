// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {
    Book,
    Command,
    Fill,
    HoldReason,
    Report,
    ReportKind,
    Status
} from "../../src/types/GedhoTypes.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

/// @notice What an accepted report does to the books, without the checks of the oracle.
contract VaultReportsTest is VaultEntrySetup {
    address internal oracle = makeAddr("gedho.oracle");

    function setUp() public override {
        super.setUp();
        vault.setLatenessCounts(true);
    }

    /// @dev A report that shows exactly what the books expect.
    function _report(ReportKind kind, uint64 time) internal view returns (Report memory r) {
        r.kind = kind;
        r.number = 1;
        r.time = time;
        r.depositsCredited = vault.totalSent();
        r.withdrawalsExecuted = vault.totalReceived();
        (int256 shortSize, int256 cash,) = vault.simulateReport(r);
        r.shortSize = uint256(shortSize);
        r.cash = cash;
    }

    function _apply(Report memory r, bool exceptional) internal {
        vm.prank(oracle);
        vault.applyReport(r, exceptional);
    }

    function test_onlyTheOracle() public {
        Report memory r = _report(ReportKind.Hourly, HOUR + 1 hours);
        vm.expectRevert(IVaultErrors.NotOracle.selector);
        vault.applyReport(r, false);
        vm.expectRevert(IVaultErrors.NotOracle.selector);
        vault.setReportHold(HoldReason.REPORT_LIMIT, true);
    }

    /// @dev The fill goes to the entry book and its command, and funding is shared by the short.
    function test_fillsAndFunding() public {
        (uint256 commandId,,) = _begin(1000e6, 0);
        Command memory c = vault.command(commandId);
        vm.warp(HOUR + 1 hours + 1 minutes);
        Report memory r = _report(ReportKind.Hourly, HOUR + 1 hours);
        r.funding = 2e6;
        r.fills = new Fill[](1);
        r.fills[0] = Fill(commandId, c.size, Math.mulDiv(c.size, PRICE, scale), 1, true);
        _apply(r, false);

        c = vault.command(commandId);
        assertTrue(c.reported);
        assertEq(c.filledSize, r.fills[0].size);
        assertEq(_entry().shortSize, c.size);
        assertGt(_entry().collateral, 0, "the entry got its part of the funding");
        assertGt(vault.book().boxReceivable, 0, "the vault the rest");
        assertEq(vault.holdReasons() & HoldReason.REPORT_LATE, 0);
    }

    function test_lateWithoutAnHourlyReport() public {
        vm.warp(HOUR + 70 minutes);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
        vm.warp(HOUR + 70 minutes + 1);
        assertEq(uint256(vault.status()), uint256(Status.Held));
        _apply(_report(ReportKind.Hourly, HOUR + 1 hours), false);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
    }

    /// @dev Every report keeps its time and the withdrawals that Lighter executed by then.
    function test_reportKeepsWithdrawalsByTime() public {
        vm.warp(HOUR + 1 hours + 30 minutes);
        Report memory r = _report(ReportKind.Hourly, HOUR + 1 hours);
        r.withdrawalsExecuted = 3e6;
        _apply(r, false);
        r = _report(ReportKind.Execution, HOUR + 1 hours + 20 minutes);
        r.number = 2;
        r.withdrawalsExecuted = 5e6;
        _apply(r, false);

        assertEq(vault.reportTime(), HOUR + 1 hours + 20 minutes);
        assertEq(vault.withdrawalsExecutedAt(HOUR + 59 minutes), 0);
        assertEq(vault.withdrawalsExecutedAt(HOUR + 1 hours), 3e6);
        assertEq(vault.withdrawalsExecutedAt(HOUR + 1 hours + 19 minutes), 3e6);
        assertEq(vault.withdrawalsExecutedAt(HOUR + 1 hours + 20 minutes), 5e6);
    }

    function test_reportEndsTheReportHolds() public {
        vm.prank(oracle);
        vault.setReportHold(HoldReason.REPORT_LIMIT | HoldReason.POSITION, true);
        assertEq(vault.holdReasons(), HoldReason.REPORT_LIMIT, "only report holds");
        vm.warp(HOUR + 1 hours + 1 minutes);
        _apply(_report(ReportKind.Hourly, HOUR + 1 hours), false);
        assertEq(vault.holdReasons(), 0);
    }

    /// @dev At a margin of the books below 5%, the cash missing after the closing is a loss.
    function test_believableLiquidationBooksTheLoss() public {
        _setPrice(229_000);
        Report memory r = _liquidation(10e6);
        _apply(r, false);
        assertEq(vault.book().shortSize, 0);
        assertEq(vault.book().adjustment, -10e6);
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
    }

    /// @dev At a margin of 50% the same report books no loss.
    function test_otherLiquidationBooksNoLoss() public {
        Report memory r = _liquidation(10e6);
        _apply(r, false);
        assertEq(vault.book().shortSize, 0);
        assertEq(vault.book().adjustment, 0);
    }

    /// @dev Round books with the same short pay the same part of the closing.
    function test_liquidationSharedByAllBooks() public {
        Book memory round;
        round.shortSize = 100 * lot;
        round.shortNotional = int256(Math.mulDiv(round.shortSize, PRICE, scale));
        vault.setRoundBooks(round, round, 0);
        vm.warp(HOUR + 30 minutes);
        Report memory r = _report(ReportKind.Execution, HOUR + 30 minutes);
        (uint80 roundId, int256 price,,,) = feed.latestRoundData();
        r.liquidated = true;
        r.liquidationRoundId = roundId;
        r.liquidatedSize = r.shortSize;
        r.liquidatedNotional = Math.mulDiv(r.shortSize, uint256(price), scale) + 7;
        r.shortSize = 0;
        r.cash -= int256(r.liquidatedNotional);
        _apply(r, false);

        (Book memory entry, Book memory leaving) = vault.roundBooks();
        assertEq(entry.shortSize, 0);
        assertEq(leaving.shortSize, 0);
        assertEq(entry.shortNotional, leaving.shortNotional, "the same part");
        assertApproxEqAbs(entry.shortNotional, 0, 1);
    }

    /// @dev The whole short closed at the latest price, and `loss` less cash than the books expect.
    function _liquidation(uint256 loss) internal returns (Report memory r) {
        vm.warp(HOUR + 30 minutes);
        r = _report(ReportKind.Execution, HOUR + 30 minutes);
        (uint80 round, int256 price,,,) = feed.latestRoundData();
        Book memory b = vault.book();
        r.liquidated = true;
        r.liquidationRoundId = round;
        r.liquidatedSize = b.shortSize;
        r.liquidatedNotional = Math.mulDiv(b.shortSize, uint256(price), scale);
        r.shortSize = 0;
        r.cash -= int256(r.liquidatedNotional + loss);
    }

    /// @dev Afterwards the books expect what the report showed.
    function test_exceptionalMakesTheBooksEqual() public {
        vm.warp(HOUR + 30 minutes);
        Report memory r = _report(ReportKind.Execution, HOUR + 30 minutes);
        r.shortSize -= 3 * lot;
        r.cash -= 7e6;
        _apply(r, true);

        Report memory next = _report(ReportKind.Execution, HOUR + 31 minutes);
        assertEq(next.shortSize, r.shortSize);
        assertEq(next.cash, r.cash);
        assertEq(vault.book().shortSize, r.shortSize);
    }
}
