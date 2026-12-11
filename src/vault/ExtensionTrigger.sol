// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {Book, Command, CommandKind, HoldReason} from "../types/GedhoTypes.sol";
import {ExtensionSwap} from "./ExtensionSwap.sol";

/// @notice What the protections share: orders that the contract sends, commands of the operator that
/// they cut short, and the sale of asset that lost its short.
abstract contract ExtensionTrigger is ExtensionSwap {
    using BookMath for Book;
    using SafeCast for uint256;

    // ---------------------------------------------------------------- orders of the contract

    /// @dev A command that the contract sends itself. It has no deadline; reports say when it is done.
    function _issueByContract(CommandKind kind, uint256 size, bool sells, uint256 assetLimit)
        internal
        returns (uint256)
    {
        Command memory c;
        c.kind = kind;
        c.sentByContract = true;
        c.issuedAt = uint64(block.timestamp);
        c.size = size;
        c.sellsAsset = sells;
        c.assetLimit = assetLimit;
        return _issueCommand(c);
    }

    /// @dev Cancels the orders of the account and sends one that only closes the short, `size` zero for all
    /// of it. Lighter can change and the codec is not trusted, so a refusal does not stop the caller: the
    /// command stays open until reports say what was filled.
    function _tryClose(uint256 size, uint256 maxPrice) internal returns (bool) {
        ILighterCodec codec = ILighterCodec(_state().codec);
        uint48 account = _state().lighterAccount;
        try codec.cancelAllOrders(account) returns (bytes memory cancel) {
            _trySendCommand(cancel);
        } catch {}
        try codec.closeShort(account, size, maxPrice) returns (bytes memory order) {
            return _trySendCommand(order);
        } catch {
            return false;
        }
    }

    // ---------------------------------------------------------------- commands of the operator

    /// @dev Open commands of the operator, also those of a round, count their fills until now only.
    function _cutOperatorCommands() internal {
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) _cut(open[i]);
    }

    function _cut(uint256 commandId) internal {
        Command storage c = _state().command[commandId];
        if (c.sentByContract || c.deadline <= block.timestamp) return;
        c.deadline = uint64(block.timestamp);
        emit CommandCut(commandId, c.deadline);
    }

    // ---------------------------------------------------------------- guard

    /// @dev Ends the hold of a guard and what it still wanted to sell.
    function _clearGuard() internal {
        _state().holds &= ~HoldReason.GUARD;
        _state().vault.assetToSell = 0;
        _state().entry.assetToSell = 0;
        _state().leaving.assetToSell = 0;
    }

    // ---------------------------------------------------------------- selling

    /// @dev Books a sale of the asset of one book. Its cost counts in the index only for the vault.
    /// @return cost Against the Chainlink price, negative is a gain.
    function _bookSale(
        Book storage b,
        bool ownsIndex,
        uint256 commandId,
        uint256 asset,
        uint256 usdg,
        uint256 price
    ) internal returns (int256 cost) {
        b.asset -= asset;
        b.capitalCash += usdg;
        b.assetToSell -= Math.min(b.assetToSell, asset);
        if (ownsIndex) cost = BookMath.valueUp(asset, price, VALUE_SCALE) - usdg.toInt256();
        emit Swapped(commandId, true, asset, usdg, price);
    }
}
