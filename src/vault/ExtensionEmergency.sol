// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CommandKind, HoldReason, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionGuard} from "./ExtensionGuard.sol";

/// @notice The protections for when reports stop, and the one of Admin. They close the whole short and
/// sell the asset of the vault. A sale that fails does not stop them.
abstract contract ExtensionEmergency is ExtensionGuard {
    function emergencyExit() external override onlyVault nonReentrant {
        uint256 before = _statusWord();
        VaultState storage s = _state();
        _requireTriggerable(HoldReason.EMERGENCY_EXIT);
        if (!_operatorSilent()) revert OperatorNotSilent(s.reportedHour);
        uint256 price = _reportPrice();
        uint256 trigger = Math.ceilDiv(_anchor() * (ONE + EMERGENCY_RISE_BPS), ONE);
        if (price < trigger) revert PriceBelowTrigger(price, trigger);

        _cutOperatorCommands();
        _clearGuard();
        uint256 commandId =
            _issueByContract(CommandKind.EmergencyExit, _allShort(), true, s.vault.asset);
        s.holds |= HoldReason.EMERGENCY_EXIT;
        // The short may be lost already, so the sale does not wait for the order.
        _tryClose(0, _worstOrderPrice(price));
        uint256 good = _goodPrice();
        if (good != 0 && s.vault.asset != 0) {
            (bool ok, uint256 spent, uint256 received) =
                _trySwap(true, s.vault.asset, _leastForSale(s.vault.asset, good));
            if (ok) {
                int256 cost = _bookSale(s.vault, true, commandId, spent, received, good);
                _addToCommand(commandId, spent, received, cost);
            }
        }
        _recordBook();
        _statusChanged(before);
    }

    // ---------------------------------------------------------------- Admin

    function closeAll() external override onlyVault onlyAdmin nonReentrant {
        _requireNotWindDown();
        if (LIGHTER.desertMode()) revert LighterStopped();
        uint256 before = _statusWord();
        VaultState storage s = _state();
        _cutOperatorCommands();
        _clearGuard();
        s.holds &= ~HoldReason.EMERGENCY_EXIT;
        _closeEverything();
        _setBase(Status.Emergency);
        _judge();
        _recordBook();
        _statusChanged(before);
    }

    function repeatClose() external override onlyVault nonReentrant {
        Status base = _state().baseStatus;
        if (base != Status.Emergency) revert StatusForbids(_status());
        if (LIGHTER.desertMode()) revert LighterStopped();
        if (_allShort() == 0) revert NothingToDo();
        uint256 open = _vaultCommand();
        if (open != 0) revert CommandOpen(open);
        _closeEverything();
        _recordBook();
    }

    /// @dev An order for the whole position. Chainlink does not have to be fresh: twice its last price.
    function _closeEverything() private {
        _issueByContract(CommandKind.AdminClose, _allShort(), true, 0);
        _tryClose(0, _closingPrice());
    }
}
