// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Book, CommandKind, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionSell} from "./ExtensionSell.sol";

/// @notice When the operator does not repair a short that is larger than the asset, anyone closes the
/// excess.
abstract contract ExtensionRepair is ExtensionSell {
    function publicAlign() external override onlyVault nonReentrant returns (uint256 commandId) {
        VaultState storage s = _state();
        if (s.baseStatus != Status.Normal) revert StatusForbids(_status());
        if (LIGHTER.desertMode()) revert LighterStopped();
        if (!_repairDue()) revert NothingToDo();
        uint256 price = _reportPrice();
        Book storage v = s.vault;
        if (v.shortSize <= v.asset) revert NothingToDo();

        // An adjustment or alignment of the operator is only cut; its fills are not closed twice.
        uint256 open = _vaultCommand();
        if (open != 0) {
            CommandKind kind = s.command[open].kind;
            if (
                s.command[open].sentByContract
                    || (kind != CommandKind.Adjust && kind != CommandKind.Align)
            ) {
                revert CommandOpen(open);
            }
            _cut(open);
            return 0;
        }
        uint256 size = Math.min(Math.ceilDiv(v.shortSize - v.asset, LOT) * LOT, v.shortSize);
        commandId = _issueByContract(CommandKind.Align, size, false, 0);
        _tryClose(size, _worstOrderPrice(price));
        _recordBook();
    }
}
