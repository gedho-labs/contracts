// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInQueue} from "./StandInQueue.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Asking Lighter again for withdrawals that it did not execute.
contract VaultRetryTest is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;

    StandInQueue internal queue;

    function setUp() public override {
        super.setUp();
        vm.warp(HOUR);
        _seed();
        usdg.mint(stranger, 1000e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 1000e6);
        lighter.gift(vault.lighterAccount(), 100e6);
        vm.stopPrank();
        vault.setBaseStatus(Status.Normal);
    }

    function _addresses() internal override returns (VaultAddresses memory a) {
        queue = new StandInQueue();
        a = super._addresses();
        a.queue = address(queue);
    }

    function _refuseWithdrawals() private {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), "margin"
        );
    }

    /// @dev A ticket whose request Lighter refused, so nothing asked for it.
    function _refusedTicket(uint256 amount) private {
        _refuseWithdrawals();
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, amount);
        vm.clearMockedCalls();
    }

    function _retry(uint256 amount) private {
        vm.prank(stranger);
        vault.retryWithdrawal(amount);
    }

    function _expectAboveLimit(uint256 amount, uint256 limit) private {
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, limit));
        _retry(amount);
    }

    function test_nothingMissing() public {
        _expectAboveLimit(1, 0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        _retry(0);
    }

    /// @dev Anyone asks for at most half of what is missing, and the request goes to the main account.
    function test_halfOfARefusedTicket() public {
        _refusedTicket(10e6);
        uint256 requests = lighter.openPriorityRequestCount();
        _expectAboveLimit(5e6 + 1, 5e6);

        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(
            0, WithdrawalPurpose.NoTicket, vault.lighterAccount(), 5e6
        );
        _retry(5e6);
        assertEq(lighter.openPriorityRequestCount(), requests + 1);
        assertEq(vault.tickets(), 1, "no ticket");
    }

    /// @dev What was asked again counts, so the next call gets half of the rest.
    function test_retryCounts() public {
        _refusedTicket(10e6);
        _retry(5e6);
        _expectAboveLimit(2.5e6 + 1, 2.5e6);
        _retry(2.5e6);
        _expectAboveLimit(1.25e6 + 1, 1.25e6);
    }

    /// @dev At most one dollar missing is asked for at once.
    function test_smallRestAtOnce() public {
        _refusedTicket(1e6);
        _expectAboveLimit(1e6 + 1, 1e6);
        _retry(1e6);
        _expectAboveLimit(1, 0);
    }

    /// @dev A request that Lighter accepted is not missing until a report that starts the window, an hour
    /// before the last report, is later than the request and the reports still do not show it executed.
    function test_acceptedRequestWaitsForAReport() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        _expectAboveLimit(1, 0);

        vault.recordReport(HOUR + 59 minutes, 0);
        _expectAboveLimit(1, 0);
        vault.recordReport(HOUR + 1 hours + 58 minutes, 0);
        _expectAboveLimit(1, 0);
        // The window starts exactly at the first report, which is after the request.
        vault.recordReport(HOUR + 1 hours + 59 minutes, 0);
        _expectAboveLimit(5e6 + 1, 5e6);
    }

    /// @dev Requests of every ticket count, also the funding sweep.
    function test_sweepCounts() public {
        vault.applyFunding(HOUR, 4e6);
        vault.sweepFunding();
        _refusedTicket(6e6);
        _expectAboveLimit(3e6 + 1, 3e6);
    }

    /// @dev The series payment and the fee wait for Lighter too.
    function test_seriesAndFeeTicketsAreMissing() public {
        vault.openSeriesTicket(6e6);
        vault.addFeeTicket(4e6);
        _expectAboveLimit(5e6 + 1, 5e6);
    }

    /// @dev Only requests since the report that starts the window count.
    function test_onlyRequestsInTheWindowCount() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        vault.recordReport(HOUR + 1 hours, 0);
        vm.warp(HOUR + 2 hours);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 4e6);
        vault.recordReport(HOUR + 2 hours + 30 minutes, 0);
        _expectAboveLimit(5e6 + 1, 5e6);
        vault.recordReport(HOUR + 3 hours + 30 minutes, 0);
        _expectAboveLimit(7e6 + 1, 7e6);
    }

    /// @dev Half of a recent request is executed: that half waits to be collected, the other half is on
    /// its way. Only the refused ticket is missing.
    function test_executedAndRecentTogether() public {
        _refusedTicket(10e6);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 4e6);
        vault.recordReport(HOUR + 30 minutes, 2e6);
        _expectAboveLimit(5e6 + 1, 5e6);
    }

    /// @dev A recent request whose money arrived and filled an older ticket does not hold the retry back.
    function test_arrivedRequestDoesNotHoldTheRetry() public {
        _refusedTicket(5e6);
        vm.warp(HOUR + 1 hours);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        usdg.mint(address(vault), 10e6);
        vault.recordReport(HOUR + 1 hours + 30 minutes, 10e6);
        vault.collect();
        assertEq(vault.ticket(1).received, 5e6, "the older ticket is full");
        assertEq(vault.ticket(2).received, 5e6);
        _expectAboveLimit(2.5e6 + 1, 2.5e6);
    }

    /// @dev Requests and executions count from the same report. A request between that report and an hour
    /// before the last report, executed since, is no answer to a newer request that is still on its way.
    function test_requestsAndExecutionsCountFromTheSameReport() public {
        vault.recordReport(HOUR + 1 hours, 0);
        vm.warp(HOUR + 1 hours + 10 minutes);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        _refusedTicket(5e6);
        usdg.mint(address(vault), 10e6);
        vault.collect();
        assertEq(vault.ticket(1).received, 10e6);
        vm.warp(HOUR + 2 hours);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        vault.recordReport(HOUR + 2 hours + 20 minutes, 10e6);
        // Only the refused ticket is missing; the newest request is still on its way.
        _expectAboveLimit(2.5e6 + 1, 2.5e6);
    }

    /// @dev Withdrawals executed before the window are no answer to a request in it.
    function test_executedBeforeTheWindowDoesNotCount() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 4e6);
        vault.recordReport(HOUR + 10 minutes, 4e6);
        vm.warp(HOUR + 2 hours);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 10e6);
        vault.recordReport(HOUR + 2 hours + 30 minutes, 4e6);
        _expectAboveLimit(1, 0);
    }

    /// @dev Executed and not collected yet is not missing.
    function test_executedIsNotMissing() public {
        _refusedTicket(10e6);
        vault.setWithdrawalsExecuted(4e6);
        _expectAboveLimit(3e6 + 1, 3e6);
        vault.setWithdrawalsExecuted(10e6);
        _expectAboveLimit(1, 0);
    }

    /// @dev Filled tickets wait for nothing.
    function test_filledTicketIsNotMissing() public {
        _refusedTicket(10e6);
        usdg.mint(address(vault), 4e6);
        vault.collect();
        _expectAboveLimit(3e6 + 1, 3e6);
    }

    /// @dev A refusal of the retry stops the call; the amount can be asked again.
    function test_refusedRetry() public {
        _refusedTicket(10e6);
        _refuseWithdrawals();
        vm.expectRevert();
        _retry(5e6);
        vm.clearMockedCalls();
        _retry(5e6);
    }

    /// @dev Requests of a subaccount do not count, so nobody holds the retry back with small ones.
    function test_subaccountDoesNotCount() public {
        _refusedTicket(10e6);
        uint256 requests = lighter.openPriorityRequestCount();
        vm.prank(stranger);
        vault.recoverFromSubaccount(vault.lighterAccount() + 1, 1);
        assertEq(lighter.openPriorityRequestCount(), requests + 1, "accepted");
        _expectAboveLimit(5e6 + 1, 5e6);
    }

    function test_notInAWindDown() public {
        _refusedTicket(10e6);
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        _retry(1e6);
    }
}
