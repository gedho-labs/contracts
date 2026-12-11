// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {ChainlinkRounds} from "../libraries/ChainlinkRounds.sol";
import {PositionMath} from "../libraries/PositionMath.sol";
import {Book, CommandKind, HoldReason, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionPosition} from "./ExtensionPosition.sol";

/// @notice Protections that anyone can start when the short is about to be lost, and the one of Admin.
/// None of them waits for the pause, and none of them fails because a sale of the asset fails.
abstract contract ExtensionGuard is ExtensionPosition {
    using BookMath for Book;
    using SafeCast for uint256;

    // ---------------------------------------------------------------- guard

    function guard(uint80 earlierRoundId) external override onlyVault nonReentrant {
        uint256 before = _statusWord();
        VaultState storage s = _state();
        _requireTriggerable(HoldReason.GUARD | HoldReason.EMERGENCY_EXIT);
        uint256 price = _reportPrice();
        uint256 anchor = _anchor();
        uint256 trigger = Math.ceilDiv(anchor * (ONE + GUARD_RISE_BPS), ONE);
        if (price < trigger) revert PriceBelowTrigger(price, trigger);
        // Without reports for two hours, or the rise that an adjustment answers for half an hour already.
        if (!_operatorSilent()) _requireSustainedRise(earlierRoundId, anchor);

        uint256 size = PositionMath.guardSize(s.vault, s.entry, s.leaving, price, VALUE_SCALE, LOT);
        if (size == 0) revert NothingToDo();
        (uint256 toVault, uint256 toEntry, uint256 toLeaving) =
            PositionMath.share(size, s.vault.shortSize, s.entry.shortSize, s.leaving.shortSize, LOT);
        // Each book sells the asset of its part of the short, as far as it has it.
        s.vault.assetToSell = Math.min(toVault, s.vault.asset);
        s.entry.assetToSell = Math.min(toEntry, s.entry.asset);
        s.leaving.assetToSell = Math.min(toLeaving, s.leaving.asset);

        _cutOperatorCommands();
        uint256 commandId = _issueByContract(
            CommandKind.Guard,
            size,
            true,
            s.vault.assetToSell + s.entry.assetToSell + s.leaving.assetToSell
        );
        s.holds |= HoldReason.GUARD;
        _tryClose(size, _worstOrderPrice(price));
        _sellForGuard(commandId);
        _recordBook();
        _statusChanged(before);
    }

    /// @dev Sells what each book has to sell at the price that trades accept, and deposits the USDG as
    /// collateral of the book that sold. A sale that fails, or a price that is not good, leaves the rest to
    /// `sellAfterTrigger`. When Lighter refuses the deposit, the USDG stays capital of the book that sold,
    /// as after `sellAfterTrigger`.
    function _sellForGuard(uint256 commandId) private {
        uint256 price = _goodPrice();
        if (price == 0) return;
        VaultState storage s = _state();
        uint256 vaultUsdg = _guardSale(s.vault, true, commandId, price);
        uint256 entryUsdg = _guardSale(s.entry, false, commandId, price);
        uint256 leavingUsdg = _guardSale(s.leaving, false, commandId, price);
        uint256 total = vaultUsdg + entryUsdg + leavingUsdg;
        if (total == 0) return;
        if (total >= P.LIGHTER_MIN_DEPOSIT && _trySendToLighter(total)) {
            _toCollateral(s.vault, vaultUsdg);
            _toCollateral(s.entry, entryUsdg);
            _toCollateral(s.leaving, leavingUsdg);
        }
        emit RoundBooksUpdated(s.entry, s.leaving);
    }

    function _guardSale(Book storage b, bool ownsIndex, uint256 commandId, uint256 price)
        private
        returns (uint256 usdg)
    {
        uint256 amount = Math.min(b.assetToSell, b.asset);
        if (amount == 0) return 0;
        (bool ok, uint256 spent, uint256 received) =
            _trySwap(true, amount, _leastForSale(amount, price));
        if (!ok) return 0;
        usdg = received;
        int256 cost = _bookSale(b, ownsIndex, commandId, spent, received, price);
        _addToCommand(commandId, spent, received, cost);
    }

    function _toCollateral(Book storage b, uint256 amount) private {
        b.capitalCash -= amount;
        b.collateral += amount.toInt256();
    }

    function _addToCommand(uint256 commandId, uint256 asset, uint256 usdg, int256 cost) internal {
        _state().command[commandId].assetTraded += asset;
        _state().command[commandId].usdgTraded += usdg;
        _state().command[commandId].cost += cost;
    }

    /// @dev The round was the price 30 minutes ago, and a rise by which an adjustment was due already.
    function _requireSustainedRise(uint80 roundId, uint256 anchor) private view {
        uint256 moment = block.timestamp - P.GUARD_SUSTAINED;
        if (!ChainlinkRounds.inForce(PRICE_FEED, roundId, moment, moment)) {
            revert RiseNotSustained(roundId);
        }
        (int256 answer,) = ChainlinkRounds.round(PRICE_FEED, roundId);
        if (uint256(answer) < Math.ceilDiv(anchor * (ONE + ADJUST_RISE_BPS), ONE)) {
            revert RiseNotSustained(roundId);
        }
    }

    // ---------------------------------------------------------------- shared checks

    /// @dev The vault runs on its short, Lighter runs, nothing of this kind was used yet, and there is a
    /// short to protect.
    function _requireTriggerable(uint256 used) internal view {
        if (_state().baseStatus != Status.Normal) revert StatusForbids(_status());
        if (LIGHTER.desertMode()) revert LighterStopped();
        if (_state().holds & used != 0) revert AlreadyTriggered();
        if (_allShort() == 0) revert NothingToDo();
    }

    /// @dev Asset price at which the book of the vault is at 2x.
    function _anchor() internal view returns (uint256 anchor) {
        anchor = _state().vault.referencePrice(VALUE_SCALE);
        if (anchor == 0) revert NothingToDo();
    }

    function _operatorSilent() internal view returns (bool) {
        return block.timestamp > _state().reportedHour + P.OPERATOR_SILENT_AFTER;
    }
}
