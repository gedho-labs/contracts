// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ExitMath} from "../libraries/ExitMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Command, CommandKind, Status, WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultEntry} from "./VaultEntry.sol";

/// @notice Leaving shares take their part of the vault into their own book, which is closed and paid.
abstract contract VaultExit is VaultEntry {
    using StatusRules for Status;
    using SafeERC20 for IERC20;

    function beginExit(uint64 roundHour, uint256 shares)
        external
        override
        onlyQueue
        nonReentrant
        returns (uint256 commandId)
    {
        if (_state().exitCommand != 0) revert RoundOpen(_state().exitHour);
        Status current = _status();
        current.requireNormalOrNoShort();
        uint256 other = _vaultCommand();
        if (other != 0) revert CommandOpen(other);

        bool hasShort = _state().vault.shortSize != 0;
        Command memory c;
        (c.size, c.assetLimit) =
            ExitMath.carve(_state(), shares, _effectiveSupply(), _goodPrice(), VALUE_SCALE, LOT);
        if (hasShort && c.size == 0) return 0;
        c.kind = CommandKind.Exit;
        c.sellsAsset = true;
        // Without a short there is no order to wait for.
        c.reported = !hasShort;
        c.issuedAt = uint64(block.timestamp);
        c.deadline = roundHour + uint64(P.ROUND_ORDER_DEADLINE);
        commandId = _issueCommand(c);
        _state().exitCommand = commandId;
        _state().exitHour = roundHour;
        emit ExitStarted(roundHour, shares);
        emit RoundBooksUpdated(_state().entry, _state().leaving);
        _recordBook();
    }

    function finalizeExit(uint64 roundHour)
        external
        override
        onlyQueue
        nonReentrant
        returns (uint256 sharesReturned, uint256 usdg)
    {
        uint256 commandId = _state().exitCommand;
        if (commandId == 0 || _state().exitHour != roundHour) revert CommandUnknown(commandId);
        Command storage c = _state().command[commandId];
        if (!c.reported) revert CommandNotReported(commandId);
        Status current = _status();
        current.requireNormalNoShortOrEmergency();

        if (_state().leaving.shortSize != 0) {
            // The rest of the short is closed first.
            if (current == Status.Emergency) revert StatusForbids(current);
            uint256 other = _vaultCommand();
            if (other != 0) revert CommandOpen(other);
        }
        uint256 before = _statusWord();
        uint256 leavingShares = _state().leavingShares;
        uint256 inVault;
        uint256 atLighter;
        (sharesReturned, inVault, atLighter) =
            ExitMath.finish(_state(), _goodPrice(), _effectiveSupply(), VALUE_SCALE, LOT, c.size);

        delete _state().leaving;
        delete _state().leavingShares;
        delete _state().exitCommand;
        delete _state().exitHour;
        _closeCommand(commandId);
        uint256 burned = leavingShares - sharesReturned;
        _burn(QUEUE, burned);
        usdg = inVault + atLighter;
        if (atLighter != 0) _askForQueue(WithdrawalPurpose.ExitPayout, roundHour, atLighter);
        emit ExitFinished(roundHour, burned, usdg);
        emit RoundBooksUpdated(_state().entry, _state().leaving);
        _recordBook();
        _judge();
        _statusChanged(before);
        if (inVault != 0) USDG.safeTransfer(QUEUE, inVault);
    }
}
