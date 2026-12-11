// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {WindDownShares} from "./WindDownShares.sol";

/// @notice What the wind-down asks of Lighter, for any account of the vault, while Lighter still runs.
abstract contract WindDownLighter is WindDownShares {
    /// @dev Keys of the operators, known or revoked, are removed, then the orders, then the short. A
    /// refusal of Lighter does not stop the rest, and anyone can call it again.
    function windDownClose(uint48 accountIndex) external override onlyVault nonReentrant {
        _requireWindDown();
        if (_lighterStopped()) revert LighterStopped();
        VaultState storage s = _state();
        ILighterCodec codec = ILighterCodec(s.codec);
        for (uint8 slot = P.MIN_API_KEY_SLOT; slot <= P.MAX_API_KEY_SLOT; ++slot) {
            if (s.slotOperator[slot] == address(0) && !s.revokedSlot[slot]) continue;
            bool accepted;
            try codec.removeApiKey(accountIndex, slot) returns (bytes memory data) {
                accepted = _trySendCommand(data);
            } catch {}
            emit KeyRemovalSent(slot, accepted);
        }
        try codec.cancelAllOrders(accountIndex) returns (bytes memory data) {
            _trySendCommand(data);
        } catch {}
        try codec.closeShort(accountIndex, 0, _closingPrice()) returns (bytes memory data) {
            _trySendCommand(data);
        } catch {}
    }

    /// @dev The receiver is always the vault. Lighter refuses more than the account has.
    function windDownWithdraw(uint48 accountIndex, uint256 amount)
        external
        override
        onlyVault
        nonReentrant
    {
        _requireWindDown();
        if (amount == 0) revert NothingToDo();
        emit WithdrawalRequested(0, WithdrawalPurpose.NoTicket, accountIndex, amount);
        _sendCommand(ILighterCodec(_state().codec).withdraw(accountIndex, amount));
    }
}
