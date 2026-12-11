// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {Book, HoldReason, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {VaultCommands} from "./VaultCommands.sol";

/// @notice The base status, the reasons of a hold, and what the vault sees from them.
abstract contract VaultStatus is VaultCommands {
    using BookMath for Book;

    uint256 internal constant REPORT_HOLDS = HoldReason.REPORT_MISMATCH | HoldReason.REPORT_LIMIT;

    function _status() internal view returns (Status) {
        Status base = _state().baseStatus;
        if (base == Status.WindDown || base == Status.Emergency) return base;
        return _holdReasons() != 0 ? Status.Held : base;
    }

    /// @dev Including the ones that come from time and price.
    function _holdReasons() internal view virtual returns (uint256 reasons) {
        reasons = _state().holds;
        if (_state().seededAt != 0 && block.timestamp > _state().reportedHour + P.REPORT_LATE_AFTER)
        {
            reasons |= HoldReason.REPORT_LATE;
        }
        if (_goodPrice() == 0) reasons |= HoldReason.PRICE;
    }

    // ---------------------------------------------------------------- judging

    /// @dev Base status and the hold for a difference between the asset and the short, after the books
    /// changed.
    function _judge() internal {
        Book storage v = _state().vault;
        bool vaultCommand = _vaultCommand() != 0;
        if (!vaultCommand && _allShort() == 0 && !_entryUnreported()) {
            Status base = _state().baseStatus;
            if (base == Status.Normal || (base == Status.Emergency && v.asset < LOT)) {
                _setBase(Status.NoShort);
                if (v.asset >= LOT) _state().lostShortAt = uint64(block.timestamp);
            }
        }
        Status now_ = _state().baseStatus;
        if (now_ == Status.NoShort && v.asset < LOT) _state().lostShortAt = 0;
        bool balanced = _balanced(v);
        if (now_ == Status.Normal && balanced) _state().lostShortAt = 0;
        if (now_ != Status.Normal || balanced) {
            _state().holds &= ~HoldReason.POSITION;
            _state().positionHeldSince = 0;
        } else if (!vaultCommand && _state().holds & HoldReason.POSITION == 0) {
            _state().holds |= HoldReason.POSITION;
            _state().positionHeldSince = uint64(block.timestamp);
        }
    }

    /// @dev The next series needs a position that was reset after this settlement. A reset that was
    /// prepared does not outlast a change of the base status.
    function _needReset() internal virtual {
        VaultState storage s = _state();
        s.seriesReady = false;
        s.resetPrepared = false;
        s.resetReserve = 0;
    }

    function _setBase(Status next) internal {
        _state().baseStatus = next;
        _needReset();
    }

    /// @dev The asset and the short of the vault differ by no more than the larger of the tolerance of
    /// the market and 0.2% of the asset.
    function _balanced(Book storage v) internal view returns (bool) {
        uint256 tolerance =
            Math.max(POSITION_TOLERANCE, v.asset * P.POSITION_TOLERANCE_BPS / 10_000);
        return SignedMath.abs(int256(v.asset) - int256(v.shortSize)) <= tolerance;
    }

    /// @dev A position that was reset or opened at 2x since the last settlement, nothing open, and a
    /// price that is good and within `SERIES_OPEN_TOLERANCE_BPS` of the price at which the vault is at 2x.
    function _readyForSeries() internal view returns (bool) {
        VaultState storage s = _state();
        if (!s.seriesReady || s.openCommands.length != 0) return false;
        uint256 price = _goodPrice();
        uint256 anchor = s.vault.referencePrice(VALUE_SCALE);
        if (price == 0 || anchor == 0) return false;
        uint256 gap = price > anchor ? price - anchor : anchor - price;
        return gap <= anchor * P.SERIES_OPEN_TOLERANCE_BPS / 10_000;
    }

    /// @dev The operator had `REPAIR_WINDOW` to remove a difference between the asset and the short.
    function _repairDue() internal view returns (bool) {
        VaultState storage s = _state();
        return s.holds & HoldReason.POSITION != 0
            && block.timestamp >= s.positionHeldSince + P.REPAIR_WINDOW;
    }

    function _allShort() internal view returns (uint256) {
        return _state().vault.shortSize + _state().entry.shortSize + _state().leaving.shortSize;
    }

    /// @dev Its fills may still come, so the vault does not lose its short yet.
    function _entryUnreported() private view returns (bool) {
        uint256 commandId = _state().entryCommand;
        return commandId != 0 && !_state().command[commandId].reported;
    }

    /// @dev Status, base status and reasons in one word, to see whether they changed.
    function _statusWord() internal view returns (uint256) {
        return _holdReasons() | uint256(_status()) << 128 | uint256(_state().baseStatus) << 136;
    }

    function _statusChanged(uint256 before) internal {
        if (_statusWord() != before) {
            emit StatusChanged(_status(), _state().baseStatus, _holdReasons());
        }
    }
}
