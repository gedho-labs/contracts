// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {PositionMath} from "../libraries/PositionMath.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {Book, Command, CommandKind, WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {VaultLighter} from "./VaultLighter.sol";

/// @notice Money between the vault and its Lighter account.
abstract contract VaultMoney is VaultLighter {
    using BookMath for Book;
    using SafeCast for int256;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- deposits

    /// @dev Capital kept to buy the asset: what the commands of the vault that buy still need at the
    /// worst price, or the purchase of a prepared reset, whichever is more. They are the same money
    /// when the reset has started. The money of a round is kept apart.
    function _reservedCapital() internal view virtual returns (uint256 reserved) {
        uint256 price = _lastPrice();
        uint256[] storage open = _state().openCommands;
        for (uint256 i; i < open.length; ++i) {
            Command storage c = _state().command[open[i]];
            if (c.kind == CommandKind.Entry || c.kind == CommandKind.Exit) continue;
            if (c.sellsAsset || c.assetTraded >= c.assetLimit) continue;
            reserved += PositionMath.purchaseCost(
                c.assetLimit - c.assetTraded, price, VALUE_SCALE, SWAP_TOLERANCE_BPS
            );
        }
        reserved = Math.max(reserved, _state().resetReserve);
    }

    /// @dev USDG of the entry that is not kept for its asset and its part of the box.
    function _freeEntryCash() internal view returns (uint256) {
        uint256 commandId = _state().entryCommand;
        if (commandId == 0) return 0;
        Command storage c = _state().command[commandId];
        // Money that is still in the vault is paid back sooner.
        if (c.reported) return 0;
        uint256 keep = _entryBox(c.size);
        if (!c.sellsAsset && c.assetTraded < c.assetLimit) {
            uint256 price = _goodPrice();
            if (price == 0) return 0;
            keep += Math.mulDiv(
                c.assetLimit - c.assetTraded,
                price * (ONE + SWAP_TOLERANCE_BPS),
                VALUE_SCALE * ONE,
                Math.Rounding.Ceil
            );
        }
        return Math.saturatingSub(_state().entry.capitalCash, keep);
    }

    /// @dev Part of the Funding Box that a short of this size takes along when it joins.
    function _entryBox(uint256 size) private view returns (uint256) {
        Book storage v = _state().vault;
        if (v.shortSize == 0) return 0;
        return Math.mulDiv(size, v.box().toUint256(), v.shortSize, Math.Rounding.Ceil);
    }

    /// @dev Books USDG of the entry as its collateral. The caller sends it.
    function _moveEntryCash(uint256 amount) internal {
        Book storage e = _state().entry;
        e.capitalCash -= amount;
        e.collateral += amount.toInt256();
        emit RoundBooksUpdated(e, _state().leaving);
    }

    /// @dev The receiver is always the vault, and Lighter may take no more than this.
    function _sendToLighter(uint256 amount) internal {
        USDG.forceApprove(address(LIGHTER), amount);
        LIGHTER.deposit(address(this), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, amount);
        _countSent(amount);
    }

    /// @dev The same, except that a refusal of Lighter only returns false, and the USDG stays here.
    function _trySendToLighter(uint256 amount) internal returns (bool sent) {
        USDG.forceApprove(address(LIGHTER), amount);
        try LIGHTER.deposit(address(this), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, amount) {
            _countSent(amount);
            return true;
        } catch {
            USDG.forceApprove(address(LIGHTER), 0);
        }
    }

    function _countSent(uint256 amount) private {
        _state().totalSent += amount;
        emit CollateralDeposited(amount, _state().totalSent);
    }

    // ---------------------------------------------------------------- withdrawals

    function _openTicket(WithdrawalPurpose purpose, uint256 ref, uint256 amount)
        internal
        returns (uint256 ticketId)
    {
        return TicketMath.open(_state(), purpose, ref, amount);
    }

    /// @dev Lighter can change and the vault cannot, so a refusal does not stop the round. The ticket stays.
    function _askForQueue(WithdrawalPurpose purpose, uint64 roundHour, uint256 amount) internal {
        uint256 ticketId = _openTicket(purpose, roundHour, amount);
        _state().queueTickets.ids.push(ticketId);
        if (!_tryWithdraw(amount)) emit WithdrawalRefused(ticketId, amount);
    }

    /// @dev From the main account. A refusal stops the caller.
    function _withdraw(uint256 amount) internal {
        _sendCommand(_withdrawal(amount));
        TicketMath.recordAsked(_state(), amount);
    }

    /// @dev From the main account. Only what Lighter accepted is counted.
    function _tryWithdraw(uint256 amount) internal returns (bool accepted) {
        accepted = _trySendCommand(_withdrawal(amount));
        if (accepted) TicketMath.recordAsked(_state(), amount);
    }

    function _withdrawal(uint256 amount) private view returns (bytes memory data) {
        return ILighterCodec(_state().codec).withdraw(_state().lighterAccount, amount);
    }

    /// @dev The receiver is always the series contract.
    function _paySeries(uint256 seriesId, uint256 amount) internal {
        USDG.safeTransfer(SERIES, amount);
        IGedhoSeries(SERIES).fundSeries(seriesId, amount);
    }

    // ---------------------------------------------------------------- arrivals

    /// @dev Lighter can change and the vault cannot, so a failure there does not stop the vault from
    /// counting money that is already here. An answer that is not one word counts as nothing pending.
    function _fetchPending() internal {
        uint16 usdg = P.LIGHTER_ASSET_USDG;
        (bool ok, bytes memory answer) = address(LIGHTER)
            .staticcall(abi.encodeCall(IZkLighter.getPendingBalance, (address(this), usdg)));
        if (!ok || answer.length != 32) return;
        uint256 pending = abi.decode(answer, (uint256));
        if (pending == 0 || pending > type(uint128).max) return;
        (ok,) = address(LIGHTER)
            .call(
                abi.encodeCall(
                    IZkLighter.withdrawPendingBalance, (address(this), usdg, uint128(pending))
                )
            );
    }

    /// @dev USDG in the vault that belongs to a book, to the protocol fee, or to the shares in a
    /// wind-down.
    function _cash() internal view returns (uint256) {
        VaultState storage s = _state();
        return s.vault.capitalCash + s.vault.boxCash + s.entry.capitalCash + s.entry.boxCash
            + s.leaving.capitalCash + s.leaving.boxCash + s.feeCash + s.windDownUsdg
            - s.windDownUsdgPaid;
    }
}
