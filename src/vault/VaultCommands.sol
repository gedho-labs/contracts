// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Command, CommandKind} from "../types/GedhoTypes.sol";
import {VaultMoney} from "./VaultMoney.sol";

/// @notice Permissions to change the short and to trade the asset.
abstract contract VaultCommands is VaultMoney {
    function _issueCommand(Command memory c) internal returns (uint256 commandId) {
        commandId = ++_state().commands;
        _state().command[commandId] = c;
        _state().openCommands.push(commandId);
        emit CommandIssued(
            commandId, c.kind, c.opensShort, c.size, c.sellsAsset, c.assetLimit, c.deadline
        );
    }

    function _closeCommand(uint256 commandId) internal {
        _state().command[commandId].finished = true;
        uint256[] storage open = _state().openCommands;
        uint256 last = open.length - 1;
        for (uint256 i; i <= last; ++i) {
            if (open[i] != commandId) continue;
            open[i] = open[last];
            open.pop();
            break;
        }
        emit CommandFinished(commandId);
    }

    /// @dev An open command of the vault itself, not of a round. Zero when there is none.
    function _vaultCommand() internal view returns (uint256) {
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) {
            CommandKind kind = _state().command[open[i]].kind;
            if (kind != CommandKind.Entry && kind != CommandKind.Exit) return open[i];
        }
        return 0;
    }

    /// @dev Whether a command of this kind is not finished.
    function _isOpen(CommandKind kind) internal view returns (bool) {
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) {
            if (_state().command[open[i]].kind == kind) return true;
        }
        return false;
    }
}
