// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultCollectTest is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;

    /// @dev 100 USD of collateral at Lighter, so that funding in the books can be withdrawn.
    function setUp() public override {
        super.setUp();
        _seed();
        usdg.mint(stranger, 1000e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 1000e6);
        lighter.gift(vault.lighterAccount(), 100e6);
        vm.stopPrank();
    }

    /// @dev One collect() fills at most fifty fee tickets. While one waits, money beside it is no
    /// withdrawal that nobody asked for.
    function test_feeTicketsFiftyAtATime() public {
        uint256 limit = P.MAX_TICKETS_FILLED;
        for (uint256 i; i <= limit; ++i) {
            vault.addFeeTicket(1e6);
        }
        vault.setWithdrawalsExecuted(100e6);
        uint256 capital = vault.book().capitalCash;
        usdg.mint(address(vault), (limit + 1) * 1e6 + 3e6);

        assertEq(vault.collect(), limit * 1e6, "fifty tickets at most");
        (uint256 cash, uint256 receivable,) = vault.fees();
        assertEq(cash, limit * 1e6);
        assertEq(receivable, 1e6);
        assertEq(vault.book().capitalCash, capital, "the last ticket keeps its money");

        assertEq(vault.collect(), 1e6 + 3e6);
        (cash, receivable,) = vault.fees();
        assertEq(cash, (limit + 1) * 1e6);
        assertEq(receivable, 0);
        assertEq(vault.book().capitalCash, capital + 3e6);
    }

    function _sweep(int256 funding) private returns (uint256) {
        vault.applyFunding(HOUR, funding);
        return vault.sweepFunding();
    }

    function _finish() private {
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
    }

    function test_fundingArrivesInTheBox() public {
        _sweep(5e6);
        int256 nav = vault.nav();
        assertEq(vault.collect(), 0, "not finished");
        _finish();

        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 5e6, true);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalReceived(5e6, 5e6);
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (5e6, 0);
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, vault.fundingIndex(), 20e18, 0);
        vm.prank(stranger);
        assertEq(vault.collect(), 5e6);

        b = vault.book();
        assertEq(b.boxCash, 5e6);
        assertEq(b.boxReceivable, 0);
        assertEq(b.collateral, 6e6);
        assertEq(b.capitalCash, 14e6);
        assertEq(vault.nav(), nav);
        assertEq(vault.totalReceived(), 5e6);
        assertEq(vault.ticket(1).received, 5e6);
        assertEq(usdg.balanceOf(address(vault)), 19e6);
    }

    /// @dev Anyone can make Lighter pay the vault before collect().
    function test_moneyThatCameWithoutCollect() public {
        _sweep(5e6);
        _finish();
        vm.prank(stranger);
        lighter.withdrawPendingBalance(address(vault), P.LIGHTER_ASSET_USDG, 5e6);
        assertEq(vault.collect(), 5e6);
        assertEq(vault.book().boxCash, 5e6);
        assertEq(vault.collect(), 0);
    }

    function test_collectTwice() public {
        _sweep(5e6);
        _finish();
        vault.collect();
        assertEq(vault.collect(), 0);
        assertEq(vault.totalReceived(), 5e6);
        _sweep(2e6);
        _finish();
        assertEq(vault.collect(), 2e6);
        assertEq(vault.book().boxCash, 7e6);
    }

    /// @dev Funding that is paid meanwhile is taken from the box at Lighter. The box owes it then.
    function test_boxOwesLighterAfterTheSweep() public {
        _sweep(5e6);
        vault.applyFunding(HOUR + 1 hours, -3e6);
        _finish();
        vault.collect();
        Book memory b = vault.book();
        assertEq(b.boxCash, 5e6);
        assertEq(b.boxReceivable, -3e6);
        vault.setReservedCapital(14e6);
        assertEq(vault.depositCollateral(), 3e6);
        assertEq(vault.book().boxCash, 2e6);
        assertEq(vault.book().boxReceivable, 0);
    }

    // ---------------------------------------------------------------- tickets

    function test_ticketsAreFilledInOrder() public {
        _sweep(5e6);
        _sweep(2e6);
        usdg.mint(address(vault), 6e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, 5e6, true);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(2, 1e6, false);
        assertEq(vault.collect(), 6e6);
        assertEq(vault.ticket(2).received, 1e6);

        usdg.mint(address(vault), 1e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(2, 1e6, true);
        assertEq(vault.collect(), 1e6);
        assertEq(vault.book().boxCash, 7e6);
    }

    /// @dev Many tickets need more than one call, and none of their money becomes capital.
    function test_manyTickets() public {
        uint256 limit = P.MAX_TICKETS_FILLED;
        for (uint256 i; i <= limit; ++i) {
            _sweep(1e6);
        }
        uint256 all = (limit + 1) * 1e6;
        usdg.mint(address(vault), all);
        vault.setWithdrawalsExecuted(all + 3e6);
        assertEq(vault.collect(), limit * 1e6);
        assertEq(vault.book().boxCash, limit * 1e6);
        assertEq(vault.book().capitalCash, 14e6);
        usdg.mint(address(vault), 3e6);
        assertEq(vault.collect(), 4e6);
        assertEq(vault.book().boxCash, all);
        assertEq(vault.book().capitalCash, 17e6);
    }

    function test_filledPartCanBeSweptAgain() public {
        _sweep(5e6);
        usdg.mint(address(vault), 2e6);
        vault.collect();
        vault.applyFunding(HOUR + 1 hours, 4e6);
        vault.sweepFunding();
        assertEq(vault.ticket(2).amount, 4e6, "only what nobody asked for");
    }

    // ---------------------------------------------------------------- money nobody asked for

    function test_giftBelongsToNoBook() public {
        Book memory b = vault.book();
        usdg.mint(address(vault), 50e6);
        assertEq(vault.collect(), 0);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.totalReceived(), 0);
    }

    /// @dev A gift fills the ticket first. The money of the ticket is the gift then.
    function test_giftFillsATicket() public {
        _sweep(5e6);
        usdg.mint(address(vault), 5e6);
        assertEq(vault.collect(), 5e6);
        _finish();
        vault.setWithdrawalsExecuted(5e6);
        assertEq(vault.collect(), 0);
        assertEq(vault.book().boxCash, 5e6);
        assertEq(usdg.balanceOf(address(vault)), 24e6);
    }

    /// @dev Withdrawn with the API key. It becomes capital when a report has seen it.
    function test_withdrawalThatNobodyAskedFor() public {
        assertTrue(lighter.withdrawWithKey(vault.lighterAccount(), 4e6));
        _finish();
        int256 nav = vault.nav();
        assertEq(vault.collect(), 0, "no report yet");
        vault.setWithdrawalsExecuted(4e6);
        assertEq(vault.collect(), 4e6);
        assertEq(vault.book().capitalCash, 18e6);
        assertEq(vault.book().collateral, 2e6);
        assertEq(vault.totalReceived(), 4e6);
        assertEq(vault.nav(), nav);
        assertEq(vault.depositCollateral(), 18e6);
        assertEq(vault.book().collateral, 20e6);
    }

    function test_unaskedWithdrawalIsLimitedByTheReport() public {
        vault.setWithdrawalsExecuted(4e6);
        usdg.mint(address(vault), 10e6);
        assertEq(vault.collect(), 4e6);
        assertEq(vault.collect(), 0);
    }

    function test_ticketsComeBeforeCapital() public {
        _sweep(5e6);
        vault.setWithdrawalsExecuted(9e6);
        usdg.mint(address(vault), 9e6);
        assertEq(vault.collect(), 9e6);
        assertEq(vault.book().boxCash, 5e6);
        assertEq(vault.book().capitalCash, 18e6);
    }

    /// @dev The money is fetched, but it stays free to be shared among all shares.
    function test_windDown() public {
        _sweep(5e6);
        _finish();
        vault.setWithdrawalsExecuted(9e6);
        usdg.mint(address(vault), 4e6);
        vault.setBaseStatus(Status.WindDown);
        Book memory b = vault.book();
        assertEq(vault.collect(), 0);
        assertEq(usdg.balanceOf(address(vault)), 23e6);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.ticket(1).received, 0);
        assertEq(vault.totalReceived(), 0);
    }

    /// @dev Money of the open round is not an arrival.
    function test_moneyOfTheRoundStaysThere() public {
        Book memory entry;
        Book memory leaving;
        (entry.capitalCash, entry.boxCash) = (10e6, 1e6);
        (leaving.capitalCash, leaving.boxCash) = (20e6, 2e6);
        vault.setRoundBooks(entry, leaving, 0);
        usdg.mint(address(vault), 33e6);
        vault.setWithdrawalsExecuted(100e6);
        assertEq(vault.collect(), 0);
        usdg.mint(address(vault), 1e6);
        assertEq(vault.collect(), 1e6);
    }

    /// @dev Lighter can change, the vault cannot. Money that is already there is still booked.
    function test_collectWhenLighterDoesNotPay() public {
        _sweep(5e6);
        _finish();
        usdg.mint(address(vault), 2e6);
        bytes4 pay = IZkLighter.withdrawPendingBalance.selector;
        vm.mockCallRevert(address(lighter), abi.encodeWithSelector(pay), "paused");
        assertEq(vault.collect(), 2e6);

        bytes4 pending = IZkLighter.getPendingBalance.selector;
        vm.mockCallRevert(address(lighter), abi.encodeWithSelector(pending), "gone");
        usdg.mint(address(vault), 1e6);
        assertEq(vault.collect(), 1e6);

        vm.clearMockedCalls();
        assertEq(vault.collect(), 2e6);
        assertEq(vault.book().boxCash, 5e6);
    }

    /// @dev Less money than the books say is no reason to fail.
    function test_collectWithMissingMoney() public {
        vm.prank(address(vault));
        usdg.transfer(stranger, 1e6);
        vault.setWithdrawalsExecuted(5e6);
        assertEq(vault.collect(), 0);
    }

    /// @dev Money that Lighter paid after it stopped is collected too.
    function test_collectAfterLighterStopped() public {
        _sweep(5e6);
        _finish();
        _sweep(2e6);
        vm.warp(vm.getBlockTimestamp() + lighter.PRIORITY_EXPIRATION());
        assertTrue(lighter.activateDesertMode());
        assertEq(vault.collect(), 5e6);
    }
}
