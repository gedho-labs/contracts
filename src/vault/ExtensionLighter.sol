// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {ExtensionViews} from "./ExtensionViews.sol";

/// @notice The codec, the operators and a withdrawal from a subaccount. The codec is not trusted: a
/// command is checked when it is sent.
abstract contract ExtensionLighter is ExtensionViews {
    function setCodec(address codec_) external override onlyVault onlyTimelock72 {
        if (codec_.code.length == 0) revert WrongMarket(codec_);
        address codecMarket = address(ILighterCodec(codec_).market());
        if (codecMarket != address(MARKET)) revert WrongMarket(codecMarket);
        address old = _state().codec;
        _state().codec = codec_;
        emit CodecChanged(old, codec_, ILighterCodec(codec_).target());
    }

    function setOperator(address operator_, uint8 slot, bytes calldata publicKey)
        external
        override
        onlyVault
        onlyTimelock24
        nonReentrant
    {
        _requireNotWindDown();
        if (_state().seededAt == 0) revert NothingToDo();
        if (slot < P.MIN_API_KEY_SLOT || slot > P.MAX_API_KEY_SLOT) revert BadApiKeySlot(slot);
        if (operator_ == address(0) || _state().operator[operator_]) revert OperatorExists();
        if (_state().slotOperator[slot] != address(0)) revert OperatorExists();
        // One address never sends both reports.
        if (operator_ == IReportOracle(ORACLE).secondReporter()) {
            revert IReportOracle.SameReporter();
        }
        _sendCommand(
            ILighterCodec(_state().codec).setApiKey(_state().lighterAccount, slot, publicKey)
        );
        _state().operator[operator_] = true;
        _state().operatorSlot[operator_] = slot;
        _state().slotOperator[slot] = operator_;
        _state().revokedSlot[slot] = false;
        emit OperatorAdded(operator_, slot, publicKey);
    }

    function revokeOperator(address operator_) external override onlyVault onlyAdmin nonReentrant {
        _requireNotWindDown();
        if (!_state().operator[operator_]) revert NothingToDo();
        uint8 slot = _state().operatorSlot[operator_];
        _state().operator[operator_] = false;
        _state().operatorSlot[operator_] = 0;
        if (_state().slotOperator[slot] == operator_) _state().slotOperator[slot] = address(0);
        _state().revokedSlot[slot] = true;
        emit OperatorRevoked(operator_, slot);
        _removeKey(slot);
    }

    /// @dev During a pause only Admin can ask again. The mark stays, so a refusal can be repeated.
    function removeRevokedKey(uint8 slot) external override onlyVault nonReentrant {
        _requireNotWindDown();
        if (CONTROL.paused() && msg.sender != CONTROL.admin()) revert Paused();
        if (!_state().revokedSlot[slot]) revert NothingToDo();
        if (_state().slotOperator[slot] != address(0)) revert OperatorExists();
        _removeKey(slot);
    }

    /// @dev The main account is refused here. Any other account is asked; Lighter pays only the owner,
    /// which is the vault, and a refusal does not stop the caller.
    function recoverFromSubaccount(uint48 accountIndex, uint256 amount)
        external
        override
        onlyVault
        nonReentrant
    {
        _requireNotWindDown();
        if (_state().seededAt == 0 || amount == 0) revert NothingToDo();
        if (accountIndex == _state().lighterAccount) revert NotSubaccount(accountIndex);
        emit WithdrawalRequested(0, WithdrawalPurpose.NoTicket, accountIndex, amount);
        if (!_trySendCommand(ILighterCodec(_state().codec).withdraw(accountIndex, amount))) {
            emit WithdrawalRefused(0, amount);
        }
    }

    function _removeKey(uint8 slot) private {
        bool accepted = _trySendCommand(
            ILighterCodec(_state().codec).removeApiKey(_state().lighterAccount, slot)
        );
        emit KeyRemovalSent(slot, accepted);
    }
}
