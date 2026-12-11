// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultWindDownSetup} from "./VaultWindDownSetup.sol";

/// @notice Anyone ends the vault for good, 14 days after the last report, or at once when Lighter stopped.
/// No round is open here.
contract VaultWindDownStartTest is VaultWindDownSetup {
    // ---------------------------------------------------------------- when

    function test_fourteenDaysAreNotEnough() public {
        vm.warp(_silent() - 1);
        vm.expectRevert(IVaultErrors.WindDownNotAllowed.selector);
        vm.prank(stranger);
        vault.startWindDown();

        vm.warp(_silent());
        vm.prank(stranger);
        vault.startWindDown();
        assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
        assertEq(uint8(vault.status()), uint8(Status.WindDown));
    }

    function test_atOnceWhenLighterStopped() public {
        Status[3] memory bases = [Status.Normal, Status.NoShort, Status.Emergency];
        _lighterStops();
        for (uint256 i; i < bases.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vault.setBaseStatus(bases[i]);
            vm.prank(stranger);
            vm.expectEmit(address(vault));
            emit IVaultEvents.WindDownStarted(true, vault.totalSupply());
            vault.startWindDown();
            assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
            vm.revertToState(snapshot);
        }
    }

    /// @dev A Lighter that does not answer has not stopped.
    function test_lighterThatFailsHasNotStopped() public {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.desertMode.selector), "gone"
        );
        vm.expectRevert(IVaultErrors.WindDownNotAllowed.selector);
        vault.startWindDown();
        vm.warp(_silent());
        vault.startWindDown();
    }

    /// @dev A Lighter that was replaced and answers with nothing has not stopped either, and does not block
    /// the start after 14 days.
    function test_lighterWithAnEmptyAnswerHasNotStopped() public {
        vm.mockCall(address(lighter), abi.encodeWithSelector(IZkLighter.desertMode.selector), "");
        vm.expectRevert(IVaultErrors.WindDownNotAllowed.selector);
        vault.startWindDown();
        vm.warp(_silent());
        vault.startWindDown();
        assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
    }

    function test_notBeforeTheSeed() public {
        VaultAddresses memory a = _addresses();
        vault = _newVault(a);
        _lighterStops();
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(IVaultErrors.WindDownNotAllowed.selector);
        vault.startWindDown();
    }

    function test_onlyOnce() public {
        _lighterStops();
        vault.startWindDown();
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.startWindDown();
    }

    /// @dev It reads no price and ignores the pause.
    function test_withoutPriceAndDuringAPause() public {
        vm.prank(guardian);
        control.pause();
        feed.setBroken(true);
        vault.setGoodPrice(0);
        vm.warp(_silent());
        vault.startWindDown();
        assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
    }

    // ---------------------------------------------------------------- what it does

    /// @dev Nothing goes to Lighter: after it stopped, every command would fail.
    function test_sendsNothingToLighter() public {
        _lighterStops();
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.deposit.selector), 0);
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), 0);
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), 0);
        vm.expectCall(
            address(lighter), abi.encodeWithSelector(IZkLighter.cancelAllOrders.selector), 0
        );
        vault.startWindDown();
    }

    function test_commandsEndAndTheSeriesIsTold() public {
        Command memory c;
        c.kind = CommandKind.Adjust;
        vault.issueCommand(c);
        c.kind = CommandKind.Guard;
        c.sentByContract = true;
        vault.issueCommand(c);
        _lighterStops();
        vault.startWindDown();
        assertEq(vault.openCommands().length, 0);
        assertTrue(vault.command(1).finished && vault.command(2).finished);
        assertEq(series.windDowns(), 1);
    }

    /// @dev The fee that was not sent is for every share. Its ticket is closed and sendFee stops.
    function test_feeIsForfeited() public {
        usdg.mint(address(vault), 7e6);
        vault.forceFee(7e6, 3e6);
        int256 collateral = vault.book().collateral;
        _lighterStops();
        vault.startWindDown();

        (uint256 cash, uint256 receivable,) = vault.fees();
        assertEq(cash, 0);
        assertEq(receivable, 0);
        assertEq(vault.book().collateral, collateral + 3e6);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.sendFee();
    }

    /// @dev Money in the vault is no longer in a book: it is for the tickets of others, then for all shares.
    function test_cashLeavesTheBooks() public {
        Book memory b = vault.book();
        b.capitalCash = 100e6;
        b.boxCash = 20e6;
        vault.setBook(b);
        uint256 supply = vault.totalSupply();
        _lighterStops();
        vault.startWindDown();
        b = vault.book();
        assertEq(b.capitalCash, 0);
        assertEq(b.boxCash, 0);
        assertEq(vault.effectiveSupply(), supply);
    }

    /// @dev What the vault refuses from now on.
    function test_whatStops() public {
        _lighterStops();
        vault.startWindDown();
        Status w = Status.WindDown;
        bytes memory forbidden = abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, w);
        vm.expectRevert(forbidden);
        vault.sweepFunding();
        vm.expectRevert(forbidden);
        vault.swapForCommand(1, 1, 0);
        vm.prank(admin);
        vm.expectRevert(forbidden);
        vault.closeAll();
    }
}
