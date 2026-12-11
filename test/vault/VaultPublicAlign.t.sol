// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice publicAlign(): anyone closes the excess short when the operator did not repair it for half an
/// hour.
contract VaultPublicAlignTest is VaultPositionSetup {
    /// @dev More short than asset, beyond the tolerance of the position.
    function _excessShort() internal {
        Book memory b = _book();
        b.asset -= GAP + lot / 2;
        vault.setBook(b);
        deal(address(asset), address(vault), b.asset);
        vault.judge();
    }

    function _due() internal {
        vm.warp(vault.positionHeldSince() + 30 minutes);
        _setPrice(160_000);
    }

    function _worst(uint256 chainlink) internal pure returns (uint256) {
        return Math.ceilDiv(chainlink * 10_500, 10_000);
    }

    // ---------------------------------------------------------------- the conditions

    function test_publicAlignWaitsHalfAnHour() public {
        _excessShort();
        vm.warp(vault.positionHeldSince() + 30 minutes - 1);
        _setPrice(160_000);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.publicAlign();
        _due();
        assertGt(vault.publicAlign(), 0);
    }

    function test_publicAlignNeedsADifference() public {
        _due();
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.publicAlign();
    }

    /// @dev More asset than short is sold, not closed.
    function test_publicAlignIsNotForAnExcessOfAsset() public {
        _unbalanced();
        _due();
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.publicAlign();
    }

    function test_publicAlignIsForANormalVault() public {
        _excessShort();
        _due();
        vault.setBaseStatus(Status.NoShort);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Held));
        vault.publicAlign();
    }

    function test_publicAlignNeedsAFreshPrice() public {
        _excessShort();
        _due();
        uint256 updatedAt = vm.getBlockTimestamp();
        vm.warp(updatedAt + 25 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, updatedAt));
        vault.publicAlign();
    }

    function test_publicAlignStopsWhenLighterStopped() public {
        _excessShort();
        _due();
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.publicAlign();
    }

    function test_publicAlignRunsDuringAPause() public {
        _excessShort();
        _due();
        vm.prank(guardian);
        control.pause();
        assertGt(vault.publicAlign(), 0);
    }

    // ---------------------------------------------------------------- what it does

    function test_publicAlignClosesTheExcessUpToTheLot() public {
        _excessShort();
        _due();
        bytes memory order = codec.closeShort(vault.lighterAccount(), GAP + lot, _worst(1600e8));
        vm.expectCall(address(lighter), order);
        uint256 id = vault.publicAlign();

        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.Align));
        assertTrue(c.sentByContract);
        assertFalse(c.opensShort);
        assertFalse(c.sellsAsset);
        assertEq(c.size, GAP + lot);
        assertEq(c.assetLimit, 0);
        assertEq(c.deadline, 0);
    }

    function test_publicAlignStaysWhenLighterRefusesTheOrder() public {
        _excessShort();
        _due();
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), "no"
        );
        uint256 id = vault.publicAlign();
        assertFalse(vault.command(id).finished);
    }

    /// @dev One order at a time: the same excess is not closed twice.
    function test_publicAlignDoesNotSendTwice() public {
        _excessShort();
        _due();
        uint256 id = vault.publicAlign();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        vault.publicAlign();
    }

    function test_finishingTheAlignmentEndsTheDifference() public {
        _excessShort();
        _due();
        uint256 id = vault.publicAlign();
        _fill(id, GAP + lot, Math.mulDiv(GAP + lot, 1600e8, scale), true);
        vault.finishCommand(id);
        Book memory b = _book();
        assertEq(b.asset, b.shortSize + lot / 2, "within the tolerance");
        assertEq(vault.holdReasons(), 0);
    }

    // ---------------------------------------------------------------- the command of the operator

    function test_publicAlignOnlyCutsAnAlignmentOfTheOperator() public {
        _excessShort();
        vm.warp(vault.positionHeldSince() + 29 minutes);
        _setPrice(160_000);
        uint256 id = _align();
        _due();
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandCut(id, uint64(vm.getBlockTimestamp()));
        assertEq(vault.publicAlign(), 0, "no order yet");
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.openCommands().length, 1);
        // The operator reports the command done, and the order goes out after that.
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        assertGt(vault.publicAlign(), 0);
    }

    function test_publicAlignOnlyCutsAnAdjustmentOfTheOperator() public {
        _excessShort();
        uint256 since = vault.positionHeldSince();
        _move(1985);
        vm.warp(since + 29 minutes);
        _setPrice(198_500);
        uint256 id = _adjust();
        vm.warp(since + 30 minutes);
        _setPrice(198_500);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.publicAlign(), 0);
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
    }

    function test_publicAlignWaitsForACommandOfTheContract() public {
        _excessShort();
        _due();
        Command memory c;
        c.kind = CommandKind.Guard;
        c.sentByContract = true;
        c.issuedAt = uint64(vm.getBlockTimestamp());
        uint256 id = vault.issueCommand(c);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        vault.publicAlign();
    }
}
