// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {Book, Status, WithdrawalPurpose, WithdrawalTicket} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultSweepTest is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;

    function setUp() public override {
        super.setUp();
        _seed();
    }

    function test_sweepAsksForTheFunding() public {
        vault.applyFunding(HOUR, 5e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(1, WithdrawalPurpose.FundingSweep, 0, 5e6);
        vm.expectCall(
            address(codec), abi.encodeCall(ILighterCodec.withdraw, (vault.lighterAccount(), 5e6))
        );
        vm.prank(stranger);
        assertEq(vault.sweepFunding(), 1);

        WithdrawalTicket memory t = vault.ticket(1);
        assertEq(uint8(t.purpose), uint8(WithdrawalPurpose.FundingSweep));
        assertEq(t.amount, 5e6);
        assertEq(t.received, 0);
        assertEq(vault.book().boxReceivable, 5e6, "still at Lighter");
        lighter.processAll();
        assertEq(lighter.withdrawalsExecuted(address(vault)), 5e6);
    }

    function test_sameMoneyIsNotAskedTwice() public {
        vault.applyFunding(HOUR, 5e6);
        vault.sweepFunding();
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.sweepFunding();

        vault.applyFunding(HOUR + 1 hours, 2e6);
        assertEq(vault.sweepFunding(), 2);
        assertEq(vault.ticket(2).amount, 2e6);
    }

    function test_smallFundingWaits() public {
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.sweepFunding();
        vault.applyFunding(HOUR, 1e6 - 1);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.sweepFunding();
        vault.applyFunding(HOUR + 1 hours, 1);
        vault.sweepFunding();
    }

    /// @dev Funding that was paid since a sweep lowers what can still be asked for.
    function test_debtIsNotSwept() public {
        vault.applyFunding(HOUR, 5e6);
        vault.sweepFunding();
        vault.applyFunding(HOUR + 1 hours, -3e6);
        vault.applyFunding(HOUR + 2 hours, 3.5e6);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.sweepFunding();
    }

    function test_notInAWindDown() public {
        vault.applyFunding(HOUR, 5e6);
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.sweepFunding();
    }

    /// @dev Nothing is recorded when Lighter does not take the command.
    function test_refusedCommand() public {
        vault.applyFunding(HOUR, 5e6);
        codec.setTarget(address(usdg));
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        vault.sweepFunding();
        codec.setTarget(address(lighter));
        assertEq(vault.sweepFunding(), 1);
    }

    function test_unknownTicketIsEmpty() public view {
        assertEq(vault.ticket(1).amount, 0);
    }

    function test_bookDoesNotChange() public {
        vault.applyFunding(HOUR, 5e6);
        Book memory b = vault.book();
        vault.sweepFunding();
        assertEq(abi.encode(vault.book()), abi.encode(b));
    }
}
