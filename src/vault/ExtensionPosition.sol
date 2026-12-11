// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {PositionMath} from "../libraries/PositionMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {
    Book,
    Command,
    CommandKind,
    HoldReason,
    Status,
    WithdrawalPurpose
} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionTrigger} from "./ExtensionTrigger.sol";

/// @notice The operator keeps the short at 2x: it shrinks when the asset rises, it follows the asset, it
/// is rebuilt between two series, and it is opened again after it was lost. Whoever finishes a command
/// closes its books.
abstract contract ExtensionPosition is ExtensionTrigger {
    using BookMath for Book;
    using StatusRules for Status;

    modifier onlyOperator() {
        if (!_state().operator[msg.sender]) revert NotOperator();
        _;
    }

    // ---------------------------------------------------------------- keeping 2x

    function startAdjustment()
        external
        override
        onlyVault
        onlyOperator
        nonReentrant
        returns (uint256 commandId)
    {
        _requireBaseNormal();
        _requireCanStart();
        Book storage v = _state().vault;
        uint256 price = _reportPrice();
        uint256 anchor = v.referencePrice(VALUE_SCALE);
        if (anchor == 0) revert NothingToDo();
        // After half an hour of a difference, only a rise that guard() also accepts.
        uint256 rise = _repairDue() ? GUARD_RISE_BPS : ADJUST_RISE_BPS;
        uint256 trigger = Math.ceilDiv(anchor * (ONE + rise), ONE);
        if (price < trigger) revert PriceBelowTrigger(price, trigger);

        uint256 size = PositionMath.reduction(v, price, VALUE_SCALE, LOT);
        if (size == 0) revert NothingToDo();
        commandId = _issueOperatorCommand(CommandKind.Adjust, false, size, true, size);
    }

    function startAlign()
        external
        override
        onlyVault
        onlyOperator
        nonReentrant
        returns (uint256 commandId)
    {
        _requireBaseNormal();
        _requireCanStart();
        // Later, anyone repairs it, and the operator cannot keep the repair from them.
        if (_repairDue()) revert StatusForbids(_status());
        _reportPrice();
        Book storage v = _state().vault;
        if (_balanced(v)) revert NothingToDo();
        if (v.shortSize > v.asset) {
            uint256 size = Math.ceilDiv(v.shortSize - v.asset, LOT) * LOT;
            return _issueOperatorCommand(CommandKind.Align, false, size, true, 0);
        }
        return _issueOperatorCommand(CommandKind.Align, false, 0, true, v.asset - v.shortSize);
    }

    // ---------------------------------------------------------------- reset and reopening

    function prepareReset()
        external
        override
        onlyVault
        onlyOperator
        whenNotPaused
        nonReentrant
        returns (uint256 ticketId)
    {
        _requireResetAllowed();
        _requireIdle();
        VaultState storage s = _state();
        Book storage v = s.vault;
        uint256 price = _reportPrice();
        TicketMath.boxToCapital(s);

        uint256 target =
            PositionMath.targetShort(v.nav(price, VALUE_SCALE), price, VALUE_SCALE, LOT);
        uint256 need = _purchase(target, v.asset, price);
        s.resetReserve = need;
        s.resetPrepared = true;
        // What Lighter already owes the capital counts, so that repeating the call asks nothing twice.
        uint256 have = v.capitalCash + s.capitalOpen;
        if (need > have) {
            uint256 missing = need - have;
            ticketId = _openTicket(WithdrawalPurpose.Capital, 0, missing);
            s.ownTickets.ids.push(ticketId);
            s.capitalOpen += missing;
            _withdraw(missing);
        }
        _recordBook();
    }

    function startReset()
        external
        override
        onlyVault
        onlyOperator
        whenNotPaused
        nonReentrant
        returns (uint256 commandId)
    {
        _requireResetAllowed();
        _requireCanStart();
        VaultState storage s = _state();
        if (!s.resetPrepared) revert NothingToDo();
        Book storage v = s.vault;
        uint256 price = _assetPrice();

        uint256 target =
            PositionMath.targetShort(v.nav(price, VALUE_SCALE), price, VALUE_SCALE, LOT);
        uint256 need = _purchase(target, v.asset, price);
        if (need > v.capitalCash) revert CapitalMissing(need - v.capitalCash);
        return _issueOperatorCommand(
            CommandKind.Reset,
            target > v.shortSize,
            _distance(target, v.shortSize),
            v.asset > target,
            _distance(target, v.asset)
        );
    }

    function startReopen()
        external
        override
        onlyVault
        onlyOperator
        nonReentrant
        returns (uint256 commandId)
    {
        VaultState storage s = _state();
        _status().requireNoShort();
        if (block.timestamp >= s.reportedHour + P.ROUND_LENGTH) {
            revert ReportNotFresh(s.reportedHour);
        }
        if (s.entryCommand != 0 || s.exitCommand != 0) {
            revert RoundOpen(s.entryCommand != 0 ? s.entryHour : s.exitHour);
        }
        _requireCanStart();
        Book storage v = s.vault;
        // After half an hour anyone may sell the asset, so a later opening would buy it twice.
        if (v.asset >= LOT && block.timestamp >= s.lostShortAt + P.REOPEN_WINDOW) {
            revert StatusForbids(Status.NoShort);
        }
        // A ticket that the capital pays must not take the money after the command reserved it.
        _collect();
        uint256 price = _assetPrice();

        int256 nav = v.nav(price, VALUE_SCALE);
        uint256 size = PositionMath.reopenSize(v, nav, price, VALUE_SCALE, LOT, SWAP_TOLERANCE_BPS);
        if (size == 0) revert NothingToDo();
        s.reopenFull = size == PositionMath.targetShort(nav, price, VALUE_SCALE, LOT);
        return _issueOperatorCommand(
            CommandKind.Reopen, true, size, v.asset > size, _distance(size, v.asset)
        );
    }

    /// @dev No reset while a series runs or its Yield is not all paid, and none during a round, whose
    /// money would take part in it.
    function _requireResetAllowed() private view {
        Status current = _status();
        if (current != Status.Normal) revert StatusForbids(current);
        VaultState storage s = _state();
        if (s.entryCommand != 0 || s.exitCommand != 0) {
            revert RoundOpen(s.entryCommand != 0 ? s.entryHour : s.exitHour);
        }
        uint256 seriesId = IGedhoSeries(SERIES).currentSeries();
        if (
            s.seriesTicket != 0
                || (seriesId != 0 && !IGedhoSeries(SERIES).seriesInfo(seriesId).settled)
        ) revert SeriesActive();
    }

    /// @dev Money that buys the asset a book still lacks for `size`, at the worst price.
    function _purchase(uint256 size, uint256 asset, uint256 price) private view returns (uint256) {
        if (size <= asset) return 0;
        return PositionMath.purchaseCost(size - asset, price, VALUE_SCALE, SWAP_TOLERANCE_BPS);
    }

    function _distance(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    // ---------------------------------------------------------------- finishing

    function finishCommand(uint256 commandId) external override onlyVault nonReentrant {
        _requireNotWindDown();
        if (commandId == 0 || commandId > _state().commands) revert CommandUnknown(commandId);
        Command storage c = _state().command[commandId];
        // Rounds finish their own commands.
        if (c.finished || c.kind == CommandKind.Entry || c.kind == CommandKind.Exit) {
            revert CommandUnknown(commandId);
        }
        if (!_isSettled(c)) revert CommandNotReported(commandId);

        uint256 before = _statusWord();
        _closeCommand(commandId);
        _chargeCost(commandId, c.cost);
        if (c.kind == CommandKind.Reset) _finishReset(c);
        if (c.kind == CommandKind.Reopen) _finishReopen(c);
        _releaseTrigger(c.kind);
        _recordBook();
        _judge();
        _statusChanged(before);
    }

    /// @dev Reports said that nothing more will be filled. A command without an order is settled when the
    /// asset is traded, when its time is over, or at once for an operator.
    function _isSettled(Command storage c) private view returns (bool) {
        if (c.size != 0 || c.sentByContract) return c.reported;
        return _state().operator[msg.sender] || block.timestamp >= c.deadline
            || c.assetLimit - Math.min(c.assetLimit, c.assetTraded) < LOT;
    }

    /// @dev A protection ends its hold when its last command is finished. An older command of the same kind
    /// that finishes later does not end the hold of a newer one.
    function _releaseTrigger(CommandKind kind) private {
        if (kind == CommandKind.Guard && !_isOpen(CommandKind.Guard)) _clearGuard();
        if (kind == CommandKind.EmergencyExit && !_isOpen(CommandKind.EmergencyExit)) {
            _state().holds &= ~HoldReason.EMERGENCY_EXIT;
        }
    }

    /// @dev A reset that was filled completely, with the asset traded to match, is ready for a series.
    function _finishReset(Command storage c) private {
        VaultState storage s = _state();
        s.resetPrepared = false;
        s.resetReserve = 0;
        s.seriesReady =
            c.filledSize >= c.size && s.baseStatus == Status.Normal && _balanced(s.vault);
    }

    function _finishReopen(Command storage c) private {
        VaultState storage s = _state();
        if (s.vault.shortSize == 0) {
            // The asset that was bought stays without a short for 30 minutes, once.
            if (s.vault.asset >= LOT && s.lostShortAt == 0) {
                s.lostShortAt = uint64(block.timestamp);
            }
            return;
        }
        if (s.baseStatus == Status.NoShort) _setBase(Status.Normal);
        s.lostShortAt = 0;
        s.seriesReady = c.filledSize >= c.size && s.reopenFull && s.baseStatus == Status.Normal
            && _balanced(s.vault);
    }

    // ---------------------------------------------------------------- helpers

    function _requireBaseNormal() private view {
        if (_state().baseStatus != Status.Normal) revert StatusForbids(_status());
    }

    /// @dev One command of the vault at a time, not shortly before the next hour, and not when Lighter
    /// stopped.
    function _requireCanStart() private view {
        _requireIdle();
        if (block.timestamp + P.MIN_COMMAND_TIME > _nextHour()) revert TooCloseToHour();
    }

    function _requireIdle() private view {
        if (LIGHTER.desertMode()) revert LighterStopped();
        uint256 open = _vaultCommand();
        if (open != 0) revert CommandOpen(open);
    }

    function _nextHour() private view returns (uint256) {
        return (block.timestamp / P.ROUND_LENGTH + 1) * P.ROUND_LENGTH;
    }

    function _issueOperatorCommand(
        CommandKind kind,
        bool opens,
        uint256 size,
        bool sells,
        uint256 assetLimit
    ) internal returns (uint256) {
        Command memory c;
        c.kind = kind;
        c.opensShort = opens;
        c.issuedAt = uint64(block.timestamp);
        c.deadline = uint64(Math.min(block.timestamp + P.COMMAND_LIFETIME, _nextHour() - 1));
        c.size = size;
        c.sellsAsset = sells;
        c.assetLimit = assetLimit;
        return _issueCommand(c);
    }
}
