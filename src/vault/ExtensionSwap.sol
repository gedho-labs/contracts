// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {BookMath} from "../libraries/BookMath.sol";
import {EntryMath} from "../libraries/EntryMath.sol";
import {Book, Command, CommandKind} from "../types/GedhoTypes.sol";
import {ExtensionMoney} from "./ExtensionMoney.sol";

/// @notice Trades of the asset for a command, only in the pool of the market and near Chainlink.
abstract contract ExtensionSwap is ExtensionMoney {
    using SafeCast for uint256;

    function swapForCommand(uint256 commandId, uint256 amountIn, uint256 minOut)
        external
        override
        onlyVault
        nonReentrant
        returns (uint256 amountOut)
    {
        _requireNotWindDown();
        if (commandId == 0 || commandId > _state().commands) revert CommandUnknown(commandId);
        Command storage c = _state().command[commandId];
        // Orders of the contract trade through the protections, not through an operator.
        if (c.finished || c.sentByContract) revert CommandUnknown(commandId);
        Book storage b = _bookOf(c.kind);
        uint256 room = _room(commandId, c, b);
        if (amountIn == 0) revert NothingToDo();
        bool sells = c.sellsAsset;
        if (amountIn > (sells ? room : b.capitalCash)) {
            revert AboveLimit(sells ? room : b.capitalCash);
        }

        uint256 price = _assetPrice();
        uint256 least = sells
            ? Math.mulDiv(
                amountIn, price * (ONE - SWAP_TOLERANCE_BPS), VALUE_SCALE * ONE, Math.Rounding.Ceil
            )
            : Math.mulDiv(
                amountIn, VALUE_SCALE * ONE, price * (ONE + SWAP_TOLERANCE_BPS), Math.Rounding.Ceil
            );
        uint256 spent;
        (spent, amountOut) = _swap(sells, amountIn, Math.max(least, minOut));
        (uint256 asset, uint256 usdg) = sells ? (spent, amountOut) : (amountOut, spent);
        if (asset > room) revert AboveLimit(room);

        c.assetTraded += asset;
        c.usdgTraded += usdg;
        if (sells) {
            b.asset -= asset;
            b.capitalCash += usdg;
            b.assetToSell -= Math.min(b.assetToSell, asset);
        } else {
            b.asset += asset;
            b.capitalCash -= usdg;
        }
        if (_costCounts(c.kind)) {
            c.cost += sells
                ? BookMath.valueUp(asset, price, VALUE_SCALE) - usdg.toInt256()
                : usdg.toInt256() - BookMath.valueDown(asset, price, VALUE_SCALE);
        }
        emit Swapped(commandId, sells, asset, usdg, price);
        if (c.kind == CommandKind.Entry || c.kind == CommandKind.Exit) {
            emit RoundBooksUpdated(_state().entry, _state().leaving);
        } else {
            _recordBook();
        }
    }

    /// @dev The book of a round for its own command, else the vault.
    function _bookOf(CommandKind kind) private view returns (Book storage) {
        if (kind == CommandKind.Entry) return _state().entry;
        if (kind == CommandKind.Exit) return _state().leaving;
        return _state().vault;
    }

    /// @dev Asset the caller may still trade: the rest of the limit, and what the book has to sell.
    /// Anyone else only trades for a round that is reported done, up to the asset its short needs:
    /// an exit sells what does not stay with its short, an entry trades towards it, and
    /// an entry without a short trades nothing.
    function _room(uint256 commandId, Command storage c, Book storage b)
        private
        view
        returns (uint256 room)
    {
        room = c.assetLimit - c.assetTraded;
        if (c.sellsAsset) room = Math.min(room, b.asset);
        if (_state().operator[msg.sender]) return room;
        if (c.kind != CommandKind.Entry && c.kind != CommandKind.Exit) revert NotOperator();
        if (!c.reported) revert CommandNotReported(commandId);
        if (c.kind == CommandKind.Entry && b.shortSize == 0) return 0;
        uint256 need = EntryMath.assetNeed(_state().vault, b.shortSize, b.asset);
        uint256 gap =
            c.sellsAsset ? Math.saturatingSub(b.asset, need) : Math.saturatingSub(need, b.asset);
        return Math.min(room, gap);
    }

    /// @dev Costs of entries, exits and resets do not lower the index.
    function _costCounts(CommandKind kind) private pure returns (bool) {
        return kind != CommandKind.Entry && kind != CommandKind.Exit && kind != CommandKind.Reset;
    }
}
