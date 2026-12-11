// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInQueue} from "./StandInQueue.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Money that Lighter pays for the queue: refunds of entries and payouts of exits.
contract VaultQueueTicketsTest is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;

    StandInQueue internal queue;

    function setUp() public override {
        super.setUp();
        _seed();
        usdg.mint(stranger, 1000e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 1000e6);
        lighter.gift(vault.lighterAccount(), 100e6);
        vm.stopPrank();
        // A seeded vault has no short. With one, tickets wait for Lighter.
        vault.setBaseStatus(Status.Normal);
    }

    function _addresses() internal override returns (VaultAddresses memory a) {
        queue = new StandInQueue();
        a = super._addresses();
        a.queue = address(queue);
    }

    function _finish() private {
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
    }

    function _checkFunding(uint256 i, uint64 hour, uint256 exitUsdg, uint256 refundUsdg)
        private
        view
    {
        StandInQueue.Funding memory f = queue.fundings()[i];
        assertEq(f.hour, hour);
        assertEq(f.exitUsdg, exitUsdg);
        assertEq(f.refundUsdg, refundUsdg);
    }

    function test_refundGoesToTheQueue() public {
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(1, WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        uint256 cash = usdg.balanceOf(address(vault));
        assertEq(vault.collect(), 0, "not finished");
        _finish();

        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 7e6, true);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalReceived(7e6, 7e6);
        vm.prank(stranger);
        assertEq(vault.collect(), 7e6);
        assertEq(usdg.balanceOf(address(queue)), 7e6);
        assertEq(usdg.balanceOf(address(vault)), cash);
        assertEq(queue.fundings().length, 1);
        _checkFunding(0, HOUR, 0, 7e6);
        assertEq(vault.totalReceived(), 7e6);
        assertEq(vault.collect(), 0);
    }

    function test_payoutGoesToTheQueue() public {
        vault.askForQueue(WithdrawalPurpose.ExitPayout, HOUR + 1 hours, 3e6);
        _finish();
        vault.collect();
        _checkFunding(0, HOUR + 1 hours, 3e6, 0);
    }

    function test_moneyArrivesInParts() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        vault.askForQueue(WithdrawalPurpose.ExitPayout, HOUR, 2e6);
        usdg.mint(address(vault), 5e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 5e6, false);
        assertEq(vault.collect(), 5e6);
        usdg.mint(address(vault), 3e6);
        assertEq(vault.collect(), 3e6);
        assertEq(vault.ticket(1).received, 7e6);
        assertEq(vault.ticket(2).received, 1e6);
        assertEq(queue.fundings().length, 3);
        _checkFunding(0, HOUR, 0, 5e6);
        _checkFunding(1, HOUR, 0, 2e6);
        _checkFunding(2, HOUR, 1e6, 0);
        assertEq(usdg.balanceOf(address(queue)), 8e6);
    }

    /// @dev Series first, then the queue, then the money that stays in the vault.
    function test_queueAfterTheSeriesBeforeTheBox() public {
        vault.applyFunding(HOUR, 4e6);
        vault.sweepFunding();
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 2e6);
        usdg.mint(address(vault), 3e6);
        assertEq(vault.collect(), 3e6);
        assertEq(vault.ticket(2).received, 2e6);
        assertEq(vault.ticket(1).received, 1e6);
        assertEq(vault.book().boxCash, 1e6);
    }

    /// @dev Money beside an open ticket of the queue is no withdrawal that nobody asked for.
    function test_openTicketKeepsItsMoney() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        vault.setWithdrawalsExecuted(20e6);
        uint256 capital = vault.book().capitalCash;
        uint256 limit = P.MAX_TICKETS_FILLED;
        for (uint256 i; i < limit; ++i) {
            vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 1);
        }
        usdg.mint(address(vault), 7e6 + limit + 3e6);
        assertEq(vault.collect(), 7e6 + limit - 1, "fifty tickets at most");
        assertEq(vault.book().capitalCash, capital);
        assertEq(vault.collect(), 1 + 3e6);
        assertEq(vault.book().capitalCash, capital + 3e6);
    }

    function test_windDownStillPaysTheQueue() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        vault.setBaseStatus(Status.WindDown);
        usdg.mint(address(vault), 9e6);
        vault.setWithdrawalsExecuted(9e6);
        assertEq(vault.collect(), 7e6);
        assertEq(usdg.balanceOf(address(queue)), 7e6);
    }

    /// @dev Without a short Lighter may be empty, so free capital in the vault pays the queue first.
    function test_withoutShortCapitalPaysTheQueue() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        assertEq(vault.collect(), 0, "with a short the ticket waits for Lighter");
        vault.setBaseStatus(Status.NoShort);
        vault.setReservedCapital(5e6);
        uint256 capital = vault.book().capitalCash;
        int256 collateral = vault.book().collateral;
        assertEq(capital, 14e6);

        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 7e6, true);
        assertEq(vault.collect(), 7e6, "paid from capital, nothing arrived");
        assertEq(usdg.balanceOf(address(queue)), 7e6);
        _checkFunding(0, HOUR, 0, 7e6);
        assertEq(vault.book().capitalCash, capital - 7e6);
        assertEq(vault.book().collateral, collateral + 7e6);
        assertEq(vault.totalReceived(), 0);

        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        vault.collect();
        assertEq(vault.ticket(2).received, 2e6, "reserved capital stays");
    }

    function test_refusalKeepsTheTicket() public {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), "changed"
        );
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRefused(1, 7e6);
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 7e6);
        assertEq(vault.ticket(1).amount, 7e6);
        usdg.mint(address(vault), 7e6);
        assertEq(vault.collect(), 7e6);
        assertEq(usdg.balanceOf(address(queue)), 7e6);
    }
}
