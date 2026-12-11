// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ISwapRouter02} from "../../src/interfaces/IUniswapV3.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice emergencyExit(): when it may be used, what it closes and sells, and that a refused order or a
/// failed sale does not keep the asset from being sold.
contract VaultEmergencyTest is VaultPositionSetup {
    /// @dev Reports have been silent for more than two hours, and the price is at `usd`.
    function _silent(uint256 usd) internal {
        vm.warp(HOUR + 2 hours + 1);
        _move(usd);
    }

    function _exit() internal returns (uint256 id) {
        vault.emergencyExit();
        uint256[] memory open = vault.openCommands();
        return open[open.length - 1];
    }

    // ---------------------------------------------------------------- the conditions

    function test_emergencyNeedsTheLargestRise() public {
        _silent(2367);
        uint256 trigger = Math.ceilDiv(vault.referencePrice() * 14_800, 10_000);
        assertGt(trigger, 2367e8);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceBelowTrigger.selector, 2367e8, trigger)
        );
        vault.emergencyExit();
        _move(2370);
        assertGt(_exit(), 0);
    }

    /// @dev Reports that are still there mean that the operator works, whatever the price does.
    function test_emergencyNeedsTwoHoursWithoutReports() public {
        vm.warp(HOUR + 2 hours - 10 minutes);
        _move(2400);
        assertEq(vm.getBlockTimestamp(), HOUR + 2 hours);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.OperatorNotSilent.selector, HOUR));
        vault.emergencyExit();
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(_exit(), 0);
    }

    function test_emergencyIsUsedOnce() public {
        _silent(2400);
        _exit();
        vm.expectRevert(IVaultErrors.AlreadyTriggered.selector);
        vault.emergencyExit();
    }

    function test_emergencyMayFollowAGuard() public {
        _silent(2400);
        vault.guard(0);
        assertEq(vault.holdReasons(), HoldReason.GUARD);
        // The guard brought the price at 2x up to the price of now, so the exit needs a new rise.
        _move(3600);
        uint256 id = _exit();
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT, "the guard is superseded");
        assertEq(_book().assetToSell, 0);
        assertEq(uint256(vault.command(id).kind), uint256(CommandKind.EmergencyExit));
    }

    function test_emergencyNeedsTheVaultOnItsShort() public {
        _silent(2400);
        vault.setBaseStatus(Status.NoShort);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.emergencyExit();
        vault.setBaseStatus(Status.Emergency);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Emergency)
        );
        vault.emergencyExit();
    }

    function test_emergencyNeedsAShort() public {
        _silent(2400);
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.emergencyExit();
    }

    function test_emergencyNeedsAFreshPrice() public {
        _silent(2400);
        uint256 updatedAt = vm.getBlockTimestamp();
        vm.warp(updatedAt + 25 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, updatedAt));
        vault.emergencyExit();
    }

    function test_emergencyStopsWhenLighterStopped() public {
        _silent(2400);
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.emergencyExit();
    }

    function test_emergencyRunsDuringAPause() public {
        _silent(2400);
        vm.prank(guardian);
        control.pause();
        assertGt(_exit(), 0);
    }

    // ---------------------------------------------------------------- what it does

    function test_emergencyClosesEverythingAndSellsTheAsset() public {
        _silent(2400);
        Book memory before = _book();
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.cancelAllOrders.selector));
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector));
        uint256 id = _exit();

        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.EmergencyExit));
        assertTrue(c.sentByContract);
        assertFalse(c.opensShort);
        assertEq(c.size, before.shortSize);
        assertEq(c.assetLimit, before.asset);
        assertEq(c.assetTraded, before.asset);

        Book memory b = _book();
        assertEq(b.asset, 0, "all of the asset is sold");
        assertEq(asset.balanceOf(address(vault)), 0);
        assertEq(b.capitalCash, c.usdgTraded, "the money stays in the vault");
        assertEq(b.shortSize, before.shortSize, "reports say what was filled");
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
    }

    /// @dev The money of the sale is not sent back to the account that may be lost.
    function test_emergencyKeepsTheMoneyFromLighter() public {
        _silent(2400);
        _exit();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Held));
        vault.depositCollateral();
    }

    function test_emergencyCloseOrderIsForTheWholeShort() public {
        _silent(2400);
        uint256 price = 2400e8;
        uint256 worst = Math.ceilDiv(price * 10_500, 10_000);
        bytes memory order = codec.closeShort(vault.lighterAccount(), 0, worst);
        vm.expectCall(address(lighter), order);
        _exit();
    }

    function test_emergencyTakesTheShortOfAllBooksIntoItsSize() public {
        Book memory e;
        e.asset = 1e18;
        e.shortSize = 1e18;
        e.shortNotional = int256(1600e6);
        e.collateral = 1600e6;
        Book memory none;
        vault.setRoundBooks(e, none, 0);
        deal(address(asset), address(vault), _book().asset + e.asset);
        _silent(2400);
        uint256 id = _exit();
        assertEq(vault.command(id).size, _book().shortSize + e.shortSize);
        (Book memory e2,) = vault.roundBooks();
        assertEq(e2.asset, e.asset, "the asset of a round is not sold here");
    }

    function test_emergencyCutsTheCommandOfTheOperator() public {
        _move(1985);
        vm.warp(HOUR + 40 minutes);
        uint256 adjust = _adjust();
        vm.warp(HOUR + 2 hours + 1);
        _move(2400);
        assertGt(vault.command(adjust).deadline, 0);
        vault.emergencyExit();
        assertLe(vault.command(adjust).deadline, vm.getBlockTimestamp());
    }

    /// @dev The short may be lost already, and the order then does nothing. The asset is sold anyway.
    function test_emergencySellsWhenLighterRefusesTheOrder() public {
        _silent(2400);
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), "no"
        );
        uint256 id = _exit();
        assertEq(_book().asset, 0);
        assertEq(vault.command(id).assetTraded, vault.command(id).assetLimit);
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
    }

    function test_emergencyKeepsTheAssetWhenTheSaleFails() public {
        _silent(2400);
        Book memory before = _book();
        vm.mockCallRevert(
            address(router), abi.encodeWithSelector(ISwapRouter02.exactInputSingle.selector), "no"
        );
        uint256 id = _exit();
        assertEq(_book().asset, before.asset);
        assertEq(vault.command(id).assetTraded, 0);
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
    }

    // ---------------------------------------------------------------- the end

    function test_finishingTheExitEndsTheHoldAndLeavesNoShort() public {
        _silent(2400);
        uint256 id = _exit();
        Command memory c = vault.command(id);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.finishCommand(id);
        _fill(id, c.size, Math.mulDiv(c.size, 2400e8, scale), true);
        vault.finishCommand(id);
        assertEq(vault.holdReasons(), 0);
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
        assertEq(_book().shortSize, 0);
    }

    /// @dev When the order did not fill, the short is still there, and the vault is back to normal.
    function test_finishingAnExitThatDidNotFillKeepsTheShort() public {
        _silent(2400);
        uint256 id = _exit();
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Normal));
        assertGt(_book().shortSize, 0);
        assertEq(_book().asset, 0);
        assertEq(vault.holdReasons(), HoldReason.POSITION, "the asset is sold, the short is not");
    }

    /// @dev A guard that was superseded and finishes late does not end the hold of a newer guard.
    function test_anOlderGuardDoesNotEndTheHoldOfANewerOne() public {
        _silent(2400);
        vault.guard(0);
        uint256[] memory open = vault.openCommands();
        uint256 first = open[0];
        _move(3600);
        uint256 exit_ = _exit();
        _fill(exit_, 0, 0, true);
        vault.finishCommand(exit_);
        assertEq(
            vault.holdReasons(), 0, "the first guard is still open, so no difference is judged"
        );

        _move(9000);
        vault.guard(0);
        _fill(first, 0, 0, true);
        vault.finishCommand(first);
        assertEq(vault.holdReasons(), HoldReason.GUARD);
    }
}
