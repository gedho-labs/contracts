// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionEmergency} from "./ExtensionEmergency.sol";

/// @notice Anyone sells the asset that has no short.
abstract contract ExtensionSell is ExtensionEmergency {
    using SafeCast for uint256;

    function sellAfterTrigger(uint256 maxAsset, uint256 minOut)
        external
        override
        onlyVault
        nonReentrant
        returns (uint256 usdg)
    {
        _requireNotWindDown();
        uint256 before = _statusWord();
        VaultState storage s = _state();
        _requireNotBuilding();
        uint256[3] memory part = _sellable(maxAsset);
        uint256 total = part[0] + part[1] + part[2];
        if (total == 0) revert NothingToDo();

        uint256 price = _assetPrice();
        uint256 commandId = _triggerCommand();
        int256 cost;
        for (uint256 i; i < 3; ++i) {
            if (part[i] == 0) continue;
            Book storage b = i == 0 ? s.vault : i == 1 ? s.entry : s.leaving;
            uint256 least =
                Math.max(_leastForSale(part[i], price), Math.ceilDiv(minOut * part[i], total));
            (uint256 spent, uint256 received) = _swap(true, part[i], least);
            usdg += received;
            cost += _bookSale(b, i == 0, commandId, spent, received, price);
        }
        if (commandId != 0) _addToCommand(commandId, total, usdg, cost);
        else _chargeCost(0, cost);
        emit RoundBooksUpdated(s.entry, s.leaving);
        _judge();
        _recordBook();
        _statusChanged(before);
    }

    /// @dev Asset that nobody keeps a short for now, by book: the vault, the entry and the leaving book,
    /// the first ones up to `maxAsset`.
    function _sellable(uint256 maxAsset) private view returns (uint256[3] memory part) {
        VaultState storage s = _state();
        Status base = s.baseStatus;
        if (base == Status.Emergency || s.holds & HoldReason.EMERGENCY_EXIT != 0) {
            part[0] = s.vault.asset;
        } else if (s.holds & HoldReason.GUARD != 0) {
            part[0] = Math.min(s.vault.assetToSell, s.vault.asset);
            part[1] = Math.min(s.entry.assetToSell, s.entry.asset);
            part[2] = Math.min(s.leaving.assetToSell, s.leaving.asset);
        } else if (_lossIsDue()) {
            part[0] = base == Status.NoShort
                ? s.vault.asset
                : Math.saturatingSub(s.vault.asset, s.vault.shortSize);
        }
        for (uint256 i; i < 3; ++i) {
            part[i] = Math.min(part[i], maxAsset);
            maxAsset -= part[i];
        }
    }

    /// @dev The asset has been without a short for the time that the operator has to repair it.
    function _lossIsDue() private view returns (bool) {
        VaultState storage s = _state();
        bool lost = s.lostShortAt != 0 && block.timestamp >= s.lostShortAt + P.REOPEN_WINDOW;
        if (s.baseStatus == Status.NoShort) return lost;
        return s.baseStatus == Status.Normal && (lost || _repairDue());
    }

    /// @dev Not while a short is opened or closed that this sale would count twice. A repair of the
    /// operator that is still due ends only after its time; later a sale ends it.
    function _requireNotBuilding() private {
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) {
            Command storage c = _state().command[open[i]];
            if (c.kind == CommandKind.Reopen || (c.kind == CommandKind.Align && c.sentByContract)) {
                revert CommandOpen(open[i]);
            }
            if (c.kind != CommandKind.Align) continue;
            // A protection has already cut it, and waiting for its report could last forever.
            if (!_protected() && !_repairDue()) revert CommandOpen(open[i]);
            _cut(open[i]);
        }
    }

    /// @dev A guard or an emergency is on, or the vault is in an emergency.
    function _protected() private view returns (bool) {
        VaultState storage s = _state();
        return s.baseStatus == Status.Emergency
            || s.holds & (HoldReason.GUARD | HoldReason.EMERGENCY_EXIT) != 0;
    }

    /// @dev The command of a protection that is still open: its sale counts for it.
    function _triggerCommand() private view returns (uint256) {
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) {
            CommandKind kind = _state().command[open[i]].kind;
            if (
                kind == CommandKind.Guard || kind == CommandKind.EmergencyExit
                    || kind == CommandKind.AdminClose
            ) return open[i];
        }
        return 0;
    }
}
