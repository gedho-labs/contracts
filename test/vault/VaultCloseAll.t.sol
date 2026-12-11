// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IGedhoAccess} from "../../src/control/GedhoAccess.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice closeAll() of Admin and repeatClose() of anyone: the whole short is closed, and the vault is in an
/// emergency until nothing is left of it.
contract VaultCloseAllTest is VaultPositionSetup {
    function _closeAll() internal returns (uint256 id) {
        vm.prank(admin);
        vault.closeAll();
        uint256[] memory open = vault.openCommands();
        return open[open.length - 1];
    }

    function _worst(uint256 chainlink) internal pure returns (uint256) {
        return Math.ceilDiv(chainlink * 10_500, 10_000);
    }

    // ---------------------------------------------------------------- closeAll

    function test_onlyAdminClosesAll() public {
        vm.prank(stranger);
        vm.expectRevert(IGedhoAccess.NotAdmin.selector);
        vault.closeAll();
        vm.prank(guardian);
        vm.expectRevert(IGedhoAccess.NotAdmin.selector);
        vault.closeAll();
        assertGt(_closeAll(), 0);
    }

    function test_closeAllClosesTheShortAtOnce() public {
        Book memory before = _book();
        bytes memory order = codec.closeShort(vault.lighterAccount(), 0, _worst(1600e8));
        vm.expectCall(address(lighter), order);
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.cancelAllOrders.selector));
        uint256 id = _closeAll();

        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.AdminClose));
        assertTrue(c.sentByContract);
        assertFalse(c.opensShort);
        assertEq(c.size, before.shortSize);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Emergency));
        assertEq(uint256(vault.status()), uint256(Status.Emergency));
        assertEq(_book().asset, before.asset, "the asset is sold by anyone, afterwards");
    }

    function test_closeAllRunsDuringAPause() public {
        vm.prank(guardian);
        control.pause();
        assertGt(_closeAll(), 0);
    }

    function test_closeAllWorksFromEveryStatusButTheWindDown() public {
        vault.setBaseStatus(Status.NoShort);
        assertGt(_closeAll(), 0, "without a short");
        vault.setBaseStatus(Status.Emergency);
        assertGt(_closeAll(), 0, "again in an emergency");
        vault.setBaseStatus(Status.WindDown);
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.closeAll();
    }

    function test_closeAllStopsWhenLighterStopped() public {
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.prank(admin);
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.closeAll();
    }

    /// @dev Chainlink may be the reason, so the worst price is twice its last price.
    function test_closeAllWithAnOldPrice() public {
        vm.warp(vm.getBlockTimestamp() + 26 hours);
        bytes memory order = codec.closeShort(vault.lighterAccount(), 0, 2 * 1600e8);
        vm.expectCall(address(lighter), order);
        assertGt(_closeAll(), 0);
    }

    function test_closeAllStaysWhenLighterRefusesTheOrder() public {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), "no"
        );
        uint256 id = _closeAll();
        assertFalse(vault.command(id).finished);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Emergency));
    }

    function test_closeAllCutsTheCommandOfTheOperator() public {
        _move(1985);
        vm.warp(HOUR + 40 minutes);
        uint256 adjust = _adjust();
        _move(2000);
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandCut(adjust, uint64(vm.getBlockTimestamp()));
        _closeAll();
        assertEq(vault.command(adjust).deadline, vm.getBlockTimestamp());
    }

    /// @dev It supersedes a guard and an exit: their holds go, and the sale is for anyone.
    function test_closeAllSupersedesGuardAndExit() public {
        vm.warp(HOUR + 2 hours + 1);
        _move(2400);
        vault.guard(0);
        _move(3600);
        vault.emergencyExit();
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
        _closeAll();
        assertEq(vault.holdReasons() & (HoldReason.GUARD | HoldReason.EMERGENCY_EXIT), 0);
        assertEq(_book().assetToSell, 0);
    }

    function test_closeAllEndsWhenTheShortAndTheAssetAreGone() public {
        uint256 id = _closeAll();
        Book memory b = _book();
        _fill(id, b.shortSize, Math.mulDiv(b.shortSize, 1600e8, scale), true);
        vault.finishCommand(id);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Emergency), "the asset is still there");
        assertEq(_book().shortSize, 0);
        // Nothing is left to sell.
        Book memory sold = _book();
        sold.asset = 0;
        vault.setBook(sold);
        deal(address(asset), address(vault), 0);
        vault.judge();
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
    }

    // ---------------------------------------------------------------- repeatClose

    function test_repeatCloseIsForAnEmergency() public {
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Normal));
        vault.repeatClose();
    }

    function test_repeatCloseWaitsForTheCommandToEnd() public {
        uint256 id = _closeAll();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        vault.repeatClose();
    }

    /// @dev Reports say that nothing was filled, so the short is still there.
    function test_repeatCloseSendsTheOrderAgain() public {
        uint256 id = _closeAll();
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        bytes memory order = codec.closeShort(vault.lighterAccount(), 0, _worst(1600e8));
        vm.expectCall(address(lighter), order);
        vault.repeatClose();
        uint256[] memory open = vault.openCommands();
        assertEq(open.length, 1);
        Command memory c = vault.command(open[0]);
        assertEq(uint256(c.kind), uint256(CommandKind.AdminClose));
        assertEq(c.size, _book().shortSize);
        assertGt(open[0], id);
    }

    function test_repeatCloseNeedsAShort() public {
        uint256 id = _closeAll();
        Book memory b = _book();
        _fill(id, b.shortSize, Math.mulDiv(b.shortSize, 1600e8, scale), true);
        vault.finishCommand(id);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.repeatClose();
    }

    function test_repeatCloseStopsWhenLighterStopped() public {
        uint256 id = _closeAll();
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.repeatClose();
    }

    function test_repeatCloseRunsDuringAPause() public {
        uint256 id = _closeAll();
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        vm.prank(guardian);
        control.pause();
        vault.repeatClose();
        assertEq(vault.openCommands().length, 1);
    }
}
