// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultSettlementSetup} from "./VaultSettlement.t.sol";

/// @notice How the rest of Yield reaches the series after its settlement.
contract VaultSettlementCollectTest is VaultSettlementSetup {
    function setUp() public override {
        super.setUp();
        _setCash(25e6, 0);
        _settle(40e6);
        assertEq(series.funded(1), 25e6);
    }

    function _arrive() private {
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
    }

    function _checkPaid(uint256 funded) private view {
        assertEq(series.funded(1), funded);
        assertEq(usdg.balanceOf(address(series)), funded);
    }

    // ---------------------------------------------------------------- from Lighter

    function test_arrivalIsPaid() public {
        assertEq(vault.collect(), 0, "not finished");
        _checkPaid(25e6);
        _arrive();
        Book memory b = vault.book();
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 15e6, true);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalReceived(15e6, 15e6);
        vm.prank(stranger);
        assertEq(vault.collect(), 15e6);
        _checkPaid(40e6);
        assertEq(vault.seriesTicket(), 0);
        assertEq(vault.totalReceived(), 15e6);
        assertEq(abi.encode(vault.book()), abi.encode(b), "the box paid at settlement");
        assertEq(vault.collect(), 0);
    }

    function test_arrivalInParts() public {
        usdg.mint(address(vault), 4e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 4e6, false);
        assertEq(vault.collect(), 4e6);
        _checkPaid(29e6);
        usdg.mint(address(vault), 11e6 - 1);
        assertEq(vault.collect(), 11e6 - 1);
        _checkPaid(40e6 - 1);
        assertEq(vault.seriesTicket(), 1);
        usdg.mint(address(vault), 1);
        assertEq(vault.collect(), 1);
        _checkPaid(40e6);
        assertEq(vault.seriesTicket(), 0);
    }

    /// @dev Never more than the payment. What is more belongs to no book.
    function test_notMoreThanThePayment() public {
        usdg.mint(address(vault), 100e6);
        assertEq(vault.collect(), 15e6);
        _checkPaid(40e6);
        assertEq(usdg.balanceOf(address(vault)), 85e6);
        assertEq(vault.collect(), 0);
    }

    function test_seriesComesBeforeTheBox() public {
        vault.applyFunding(HOUR + 1 hours, 5e6);
        vault.sweepFunding();
        usdg.mint(address(vault), 10e6);
        assertEq(vault.collect(), 10e6);
        _checkPaid(35e6);
        assertEq(vault.ticket(2).received, 0);
        usdg.mint(address(vault), 8e6);
        assertEq(vault.collect(), 8e6);
        _checkPaid(40e6);
        assertEq(vault.ticket(2).received, 3e6);
        assertEq(vault.book().boxCash, 3e6);
    }

    function test_withdrawalThatNobodyAskedForComesLast() public {
        vault.setWithdrawalsExecuted(20e6);
        usdg.mint(address(vault), 20e6);
        assertEq(vault.collect(), 20e6);
        _checkPaid(40e6);
        assertEq(vault.book().capitalCash, 5e6);
        assertEq(vault.totalReceived(), 20e6);
    }

    // ---------------------------------------------------------------- from the vault

    function test_boxPaysTheRest() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (6e6, 0.08e6);
        vault.setBook(b);
        usdg.mint(address(vault), 6e6);
        int256 nav = vault.nav();
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 6e6, false);
        assertEq(vault.collect(), 6e6, "paid from the box, nothing arrived");
        _checkPaid(31e6);
        _checkBook(0, 6.08e6, 0, 10_020e6);
        assertEq(vault.nav(), nav);
        assertEq(vault.totalReceived(), 0);
    }

    function test_capitalPaysTheRest() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable, b.capitalCash) = (6e6, 0.08e6, 100e6);
        vault.setBook(b);
        usdg.mint(address(vault), 106e6);
        int256 nav = vault.nav();
        assertEq(vault.collect(), 15e6, "paid from capital and the box, nothing arrived");
        _checkPaid(40e6);
        _checkBook(0, 6.08e6, 91e6, 10_029e6);
        assertEq(vault.nav(), nav);
        assertEq(vault.seriesTicket(), 0);
        assertEq(vault.collect(), 0);
    }

    function test_reservedCapitalStays() public {
        Book memory b = vault.book();
        b.capitalCash = 20e6;
        vault.setBook(b);
        usdg.mint(address(vault), 20e6);
        vault.setReservedCapital(20e6);
        assertEq(vault.collect(), 0);
        _checkPaid(25e6);
        vault.setReservedCapital(12e6);
        vault.collect();
        _checkPaid(33e6);
        _checkBook(0, 0.08e6, 12e6, 10_028e6);
        vault.setReservedCapital(50e6);
        vault.collect();
        _checkPaid(33e6);
    }

    function test_arrivalsAndCashTogether() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (3e6, 0.08e6);
        vault.setBook(b);
        usdg.mint(address(vault), 3e6 + 10e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 10e6, false);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 3e6, false);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalReceived(10e6, 10e6);
        assertEq(vault.collect(), 13e6, "10 arrived and 3 came from the box");
        _checkPaid(38e6);
        assertEq(series.payments(), 2, "one for the settlement, one for both");
    }

    /// @dev The vault paid first. What Lighter sends later becomes capital once a report has seen it.
    function test_moneyThatComesAfterTheVaultPaid() public {
        Book memory b = vault.book();
        b.capitalCash = 15e6;
        vault.setBook(b);
        usdg.mint(address(vault), 15e6);
        vault.collect();
        _checkPaid(40e6);
        _checkBook(0, 0.08e6, 0, 10_035e6);
        _arrive();
        assertEq(vault.collect(), 0, "no report yet");
        vault.setWithdrawalsExecuted(15e6);
        assertEq(vault.collect(), 15e6);
        _checkBook(0, 0.08e6, 15e6, 10_020e6);
        _checkPaid(40e6);
    }

    // ---------------------------------------------------------------- statuses

    function test_inEveryStatus() public {
        for (uint256 i; i <= uint256(type(Status).max); ++i) {
            vault.setBaseStatus(Status(i));
            usdg.mint(address(vault), 2e6);
            assertEq(vault.collect(), 2e6);
            _checkPaid(25e6 + 2e6 * (i + 1));
        }
    }

    /// @dev Arrivals pay the series. The rest, and the cash of the vault, is for all shares.
    function test_windDown() public {
        vault.applyFunding(HOUR + 1 hours, 5e6);
        vault.sweepFunding();
        Book memory b = vault.book();
        (b.boxCash, b.capitalCash) = (3e6, 100e6);
        vault.setBook(b);
        usdg.mint(address(vault), 103e6 + 4e6);
        vault.setBaseStatus(Status.WindDown);
        vault.setWithdrawalsExecuted(1000e6);
        assertEq(vault.collect(), 4e6);
        _checkPaid(29e6);
        assertEq(abi.encode(vault.book()), abi.encode(b));

        usdg.mint(address(vault), 30e6);
        assertEq(vault.collect(), 11e6);
        _checkPaid(40e6);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.ticket(2).received, 0);
        assertEq(vault.totalReceived(), 15e6);
    }

    /// @dev Lighter can change, the vault cannot.
    function test_whenLighterDoesNotPay() public {
        _arrive();
        bytes4 pay = IZkLighter.withdrawPendingBalance.selector;
        vm.mockCallRevert(address(lighter), abi.encodeWithSelector(pay), "paused");
        usdg.mint(address(vault), 2e6);
        assertEq(vault.collect(), 2e6);
        _checkPaid(27e6);
        vm.clearMockedCalls();
        assertEq(vault.collect(), 13e6);
        _checkPaid(40e6);
    }

    function test_afterLighterStopped() public {
        _arrive();
        vault.applyFunding(HOUR + 1 hours, 5e6);
        vault.sweepFunding();
        vm.warp(vm.getBlockTimestamp() + lighter.PRIORITY_EXPIRATION());
        assertTrue(lighter.activateDesertMode());
        assertEq(vault.collect(), 15e6);
        _checkPaid(40e6);
    }

    /// @dev Payments that were converted from sweeps arrive like any other.
    function test_convertedSweeps() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (0, 30e6);
        vault.setBook(b);
        _arrive();
        vault.collect();
        vault.sweepFunding();
        series.settle(vault, 2, 20e6);
        assertEq(vault.ticket(2).amount, 10e6);
        assertEq(vault.ticket(3).amount, 20e6);
        _arrive();
        assertEq(vault.collect(), 30e6);
        assertEq(series.funded(2), 20e6);
        assertEq(vault.book().boxCash, 10e6);
        assertEq(vault.book().boxReceivable, 0);
        assertEq(vault.sweepsOpen(), 0);
        assertEq(vault.seriesTicket(), 0);
    }
}
