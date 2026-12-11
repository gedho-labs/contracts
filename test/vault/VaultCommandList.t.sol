// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Command, CommandKind} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultCommandListTest is VaultSetup {
    function _command(CommandKind kind, uint256 size) private view returns (Command memory c) {
        c.kind = kind;
        c.opensShort = true;
        c.issuedAt = uint64(block.timestamp);
        c.deadline = uint64(block.timestamp + 25 minutes);
        c.size = size;
        c.sellsAsset = true;
        c.assetLimit = 3e18;
    }

    function test_firstCommandIsOne() public {
        Command memory c = _command(CommandKind.Entry, 1e18);
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandIssued(1, CommandKind.Entry, true, 1e18, true, 3e18, c.deadline);
        assertEq(vault.issueCommand(c), 1);
        assertEq(abi.encode(vault.command(1)), abi.encode(c));
        assertEq(vault.openCommands().length, 1);
        assertEq(vault.openCommands()[0], 1);
    }

    function test_unknownCommandIsEmpty() public view {
        Command memory none;
        assertEq(abi.encode(vault.command(7)), abi.encode(none));
    }

    function test_closedCommandLeavesTheList() public {
        vault.issueCommand(_command(CommandKind.Entry, 1e18));
        vault.issueCommand(_command(CommandKind.Exit, 2e18));
        vault.issueCommand(_command(CommandKind.Adjust, 3e18));

        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandFinished(1);
        vault.closeCommand(1);
        assertTrue(vault.command(1).finished);
        assertFalse(vault.command(2).finished);
        uint256[] memory open = vault.openCommands();
        assertEq(open.length, 2);
        assertEq(open[0], 3);
        assertEq(open[1], 2);

        vault.closeCommand(2);
        vault.closeCommand(3);
        assertEq(vault.openCommands().length, 0);
        assertEq(vault.issueCommand(_command(CommandKind.Align, 1e18)), 4);
    }
}
