// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {
    Book,
    Report,
    ReportKind,
    Status,
    WithdrawalPurpose,
    WithdrawalTicket
} from "../../src/types/GedhoTypes.sol";
import {ProtocolFeeSetup} from "./ProtocolFee.t.sol";

/// @notice The fee of a series whose Funding Box is at Lighter: 100 USD of funding, a fee of 10 USD less
/// one unit of rounding.
contract FeeCollectionTest is ProtocolFeeSetup {
    uint256 internal constant FEE_USDG = 10e6 - 1;

    function setUp() public override {
        super.setUp();
        vault.applyFunding(uint64(block.timestamp), 100e6);
        _mature();
        _setPrice(START_PRICE);
    }

    function _yield() internal view returns (uint256) {
        return series.seriesInfo(1).yieldUsdg;
    }

    function _fees() internal view returns (uint256 cash, uint256 receivable) {
        (cash, receivable,) = vault.fees();
    }

    // ---------------------------------------------------------------- the ticket

    /// @dev The fee waits in a ticket of its own, which was asked from Lighter.
    function test_feeWaitsInItsTicket() public {
        vm.expectEmit(address(vault));
        emit IVaultEvents.FeeCharged(1, FEE_USDG, 0, vault.fundingIndex() - 998_003_892_215_569);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(1, WithdrawalPurpose.FeeWithdrawal, 1, FEE_USDG);
        series.settle();

        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash, 0);
        assertEq(receivable, FEE_USDG);
        WithdrawalTicket memory t = vault.ticket(1);
        assertEq(uint256(t.purpose), uint256(WithdrawalPurpose.FeeWithdrawal));
        assertEq(t.ref, 1);
        assertEq(t.amount, FEE_USDG);
        assertEq(t.received, 0);
        assertEq(vault.seriesTicket(), 2, "the Yield has its own ticket");
        Book memory b = vault.book();
        assertEq(b.boxCash, 0);
        assertEq(b.boxReceivable, int256(100e6 - FEE_USDG - _yield()));
    }

    /// @dev No ticket when the vault has the fee.
    function test_noTicketForAFeeInTheVault() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (100e6, 0);
        vault.setBook(b);
        deal(address(usdg), address(vault), 100e6);
        series.settle();
        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash, FEE_USDG);
        assertEq(receivable, 0);
        assertEq(vault.tickets(), 0);

        // The fee in the vault is not money that arrived for a ticket.
        vault.applyFunding(uint64(block.timestamp), 5e6);
        vault.sweepFunding();
        assertEq(vault.collect(), 0);
        (cash,) = _fees();
        assertEq(cash, FEE_USDG);
        assertEq(vault.ticket(1).received, 0);
    }

    /// @dev The fee is junior: it takes the box at Lighter first, so that the Yield is paid at once from
    /// the cash in the vault, as without a fee.
    function test_yieldKeepsTheCashInTheVault() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (90e6, 10e6);
        vault.setBook(b);
        deal(address(usdg), address(vault), 90e6);
        series.settle();
        assertEq(series.seriesInfo(1).yieldUsdgFunded, _yield(), "the Yield does not wait");
        assertEq(vault.seriesTicket(), 0);
        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash, 0);
        assertEq(receivable, FEE_USDG);
    }

    /// @dev Money of the box already asked for becomes the fee; only the rest is asked again.
    function test_sweepBecomesTheFee() public {
        vault.sweepFunding();
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketConverted(1, 2, FEE_USDG);
        series.settle();
        assertEq(vault.ticket(1).amount, 100e6 - FEE_USDG - _yield(), "the rest of the sweep");
        assertEq(vault.ticket(2).amount, FEE_USDG);
        assertEq(uint256(vault.ticket(2).purpose), uint256(WithdrawalPurpose.FeeWithdrawal));
        assertEq(vault.ticket(3).amount, _yield());

        // The sweep arrives as it was asked: the Yield first, then the rest of the sweep, then the fee.
        usdg.mint(address(vault), 100e6);
        vault.collect();
        assertEq(series.seriesInfo(1).yieldUsdgFunded, _yield());
        assertEq(vault.ticket(1).received, vault.ticket(1).amount);
        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash, FEE_USDG);
        assertEq(receivable, 0);
        assertEq(vault.sweepsOpen(), 0);
    }

    /// @dev The settlement goes on, and the ticket stays open.
    function test_lighterRefuses() public {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), "changed"
        );
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRefused(1, FEE_USDG);
        series.settle();
        assertTrue(series.seriesInfo(1).settled);
        (, uint256 receivable) = _fees();
        assertEq(receivable, FEE_USDG);
    }

    // ---------------------------------------------------------------- arrivals

    /// @dev The Yield is filled first, the fee after it.
    function test_yieldBeforeTheFee() public {
        series.settle();
        uint256 yield = _yield();
        usdg.mint(address(vault), yield - 1);
        assertEq(vault.collect(), yield - 1);
        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash + (FEE_USDG - receivable), 0, "the fee waits");

        usdg.mint(address(vault), 1 + FEE_USDG);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(2, 1, true);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketFilled(1, FEE_USDG, true);
        assertEq(vault.collect(), 1 + FEE_USDG);
        (cash, receivable) = _fees();
        assertEq(cash, FEE_USDG);
        assertEq(receivable, 0);
        assertEq(series.seriesInfo(1).yieldUsdgFunded, yield);
        assertEq(vault.totalReceived(), yield + FEE_USDG);
        assertEq(usdg.balanceOf(address(vault)), FEE_USDG, "the fee stays in the vault");
        assertEq(vault.collect(), 0);
    }

    /// @dev A part of the fee arrives, and the rest later.
    function test_feeInParts() public {
        series.settle();
        usdg.mint(address(vault), _yield() + 4e6);
        vault.collect();
        (uint256 cash, uint256 receivable) = _fees();
        assertEq(cash, 4e6);
        assertEq(receivable, FEE_USDG - 4e6);
        assertEq(vault.ticket(1).received, 4e6);
        usdg.mint(address(vault), FEE_USDG - 4e6);
        vault.collect();
        (cash, receivable) = _fees();
        assertEq(cash, FEE_USDG);
        assertEq(receivable, 0);
    }

    /// @dev The fee at Lighter is still in the cash that a report must show, until it arrives.
    function test_reportsStillMatch() public {
        Report memory r;
        r.kind = ReportKind.Execution;
        r.depositsCredited = vault.totalSent();
        r.withdrawalsExecuted = vault.totalReceived();
        (, int256 before,) = vault.simulateReport(r);

        series.settle();
        (, int256 cash,) = vault.simulateReport(r);
        assertEq(cash, before, "nothing left Lighter");

        uint256 out = _yield() + FEE_USDG;
        r.withdrawalsExecuted += out;
        (, cash,) = vault.simulateReport(r);
        assertEq(cash, before - int256(out), "Lighter paid both");

        usdg.mint(address(vault), out);
        vault.collect();
        (, cash,) = vault.simulateReport(r);
        assertEq(cash, before - int256(out), "and they arrived");
    }

    // ---------------------------------------------------------------- to the treasury

    /// @dev The fee of a box that was in the vault.
    function _feeInTheVault() internal {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (100e6, 0);
        vault.setBook(b);
        deal(address(usdg), address(vault), 100e6);
        series.settle();
    }

    /// @dev Anyone sends it, always to the treasury, and only once.
    function test_sendFee() public {
        _feeInTheVault();
        vm.expectEmit(address(vault));
        emit IVaultEvents.FeeSent(treasury, FEE_USDG);
        vm.prank(stranger);
        assertEq(vault.sendFee(), FEE_USDG);
        assertEq(usdg.balanceOf(treasury), FEE_USDG);
        (uint256 cash,) = _fees();
        assertEq(cash, 0);
        assertEq(vault.sendFee(), 0, "nothing twice");
        assertEq(usdg.balanceOf(treasury), FEE_USDG);
    }

    /// @dev The fee that was at Lighter, after it arrived.
    function test_sendFeeAfterItArrived() public {
        series.settle();
        assertEq(vault.sendFee(), 0, "not here yet");
        usdg.mint(address(vault), _yield() + FEE_USDG);
        vault.collect();
        assertEq(vault.sendFee(), FEE_USDG);
        assertEq(usdg.balanceOf(treasury), FEE_USDG);
        assertEq(usdg.balanceOf(address(vault)), 0);
    }

    function test_newTreasury() public {
        _feeInTheVault();
        address other = makeAddr("gedho.otherTreasury");
        _throughTimelock(timelock72, address(control), abi.encodeCall(control.setTreasury, (other)));
        vault.sendFee();
        assertEq(usdg.balanceOf(other), FEE_USDG);
        assertEq(usdg.balanceOf(treasury), 0);
    }

    function test_sendFeeDuringAPause() public {
        _feeInTheVault();
        vm.prank(guardian);
        control.pause();
        assertEq(vault.sendFee(), FEE_USDG);
    }

    /// @dev In a wind-down the fee belongs to the owners of FV.
    function test_notInAWindDown() public {
        _feeInTheVault();
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.sendFee();
    }
}
