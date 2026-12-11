// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {EntryMath} from "../libraries/EntryMath.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {Book, Round, Status, WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {WindDownBase} from "./WindDownBase.sol";

/// @notice The start of the wind-down. It reads no price, sends nothing to Lighter and ignores the pause,
/// so that it runs when Chainlink, Lighter and every role are gone.
abstract contract WindDownStart is WindDownBase {
    using SafeCast for int256;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    function startWindDown() external override onlyVault nonReentrant {
        VaultState storage s = _state();
        if (s.baseStatus == Status.WindDown) revert StatusForbids(Status.WindDown);
        bool stopped = _lighterStopped();
        bool silent = block.timestamp > s.reportedHour + P.WIND_DOWN_AFTER;
        if (s.seededAt == 0 || !(stopped || silent)) revert WindDownNotAllowed();

        uint256 before = _statusWord();
        _endRound();
        _endCommands();
        _forfeitFee();
        IGedhoSeries(SERIES).beginWindDown();
        // From now on all USDG in the vault is for the tickets of others first, then for every share.
        s.vault.capitalCash = 0;
        s.vault.boxCash = 0;
        s.vault.assetToSell = 0;
        _setBase(Status.WindDown);
        s.windDownAt = uint64(block.timestamp);
        s.windDownSupply = totalSupply();
        emit WindDownStarted(stopped, s.windDownSupply);
        _recordBook();
        _statusChanged(before);
    }

    /// @dev Lighter can change. An answer that fails, or that is not one word, is not a stop.
    function _lighterStopped() internal view returns (bool) {
        (bool ok, bytes memory answer) =
            address(LIGHTER).staticcall(abi.encodeCall(IZkLighter.desertMode, ()));
        return ok && answer.length == 32 && abi.decode(answer, (uint256)) == 1;
    }

    // ---------------------------------------------------------------- the open round

    /// @dev The exit book comes back with all its shares. The entry book goes back, joins without a price,
    /// or joins whole, by how far its command got. Money for the queue at Lighter waits in a ticket that
    /// is not asked for.
    function _endRound() private {
        VaultState storage s = _state();
        bool entry = s.entryCommand != 0;
        if (!entry && s.exitCommand == 0) return;
        uint64 hour = entry ? s.entryHour : s.exitHour;

        uint256 returned = s.leavingShares;
        _add(s.vault, s.leaving);
        delete s.leaving;
        delete s.leavingShares;
        delete s.exitCommand;
        delete s.exitHour;

        uint256 shares;
        uint256 refundAsset;
        uint256 inVault;
        uint256 atLighter;
        if (entry) (shares, refundAsset, inVault, atLighter) = _endEntry(hour);
        emit RoundBooksUpdated(s.entry, s.leaving);

        IGedhoQueue(QUEUE).abortRound(shares, inVault + atLighter, refundAsset, returned);
        if (atLighter != 0) {
            s.queueTickets.ids
                .push(TicketMath.open(s, WithdrawalPurpose.EntryRefund, hour, atLighter));
        }
        if (shares != 0) _mint(QUEUE, shares);
        if (refundAsset != 0) ASSET.safeTransfer(QUEUE, refundAsset);
        if (inVault != 0) {
            USDG.safeTransfer(QUEUE, inVault);
            IGedhoQueue(QUEUE).fundRound(hour, 0, inVault);
        }
    }

    function _endEntry(uint64 hour)
        private
        returns (uint256 shares, uint256 refundAsset, uint256 inVault, uint256 atLighter)
    {
        VaultState storage s = _state();
        bool reported = s.command[s.entryCommand].reported;
        if (reported && s.entry.shortSize == 0) {
            (refundAsset, inVault, atLighter) = EntryMath.refund(s, VALUE_SCALE);
        } else {
            Round memory r = IGedhoQueue(QUEUE).round(hour);
            if (reported) {
                (shares, refundAsset, inVault) = _joinWithoutPrice(r);
            } else {
                // What it holds is not known, so all of it joins at the price of the round.
                _add(s.vault, s.entry);
                if (r.sharePrice != 0) {
                    shares = Math.mulDiv(r.entryValue, P.SHARE_PRICE_SCALE, r.sharePrice);
                }
            }
        }
        delete s.entry;
        delete s.entryCommand;
        delete s.entryHour;
        delete s.entryPrice;
    }

    /// @dev The book brings its asset, USDG and short in the proportions of the vault. The prices of the
    /// round only limit its shares. Asset beyond its part, and USDG in the vault beyond its part, go back;
    /// the rest is for everyone.
    function _joinWithoutPrice(Round memory r)
        private
        returns (uint256 shares, uint256 refundAsset, uint256 refundUsdg)
    {
        Book storage v = _state().vault;
        Book memory e = _state().entry;
        uint256 size = e.shortSize;
        uint256 vaultCash = SignedMath.max(_allCash(v), 1).toUint256();
        uint256 needAsset;
        uint256 needCash;
        if (v.shortSize != 0) {
            needAsset = Math.mulDiv(size, v.asset, v.shortSize, Math.Rounding.Ceil);
            needCash = Math.mulDiv(size, vaultCash, v.shortSize, Math.Rounding.Ceil);
        }
        int256 cash = _allCash(e);
        uint256 asset = Math.min(e.asset, needAsset);
        uint256 cashIn = Math.min(SignedMath.max(cash, 0).toUint256(), needCash);
        if (v.shortSize != 0 && v.asset != 0) {
            uint256 supply = _effectiveSupply();
            shares = Math.min(
                Math.mulDiv(size, supply, v.shortSize),
                Math.min(
                    Math.mulDiv(supply, asset, v.asset), Math.mulDiv(supply, cashIn, vaultCash)
                )
            );
            int256 value = BookMath.valueDown(asset, r.assetPrice, VALUE_SCALE) + cashIn.toInt256()
                - BookMath.valueUp(size, r.assetPrice, VALUE_SCALE);
            shares = value <= 0 || r.sharePrice == 0
                ? 0
                : Math.min(shares, Math.mulDiv(uint256(value), P.SHARE_PRICE_SCALE, r.sharePrice));
        }
        refundAsset = e.asset - asset;
        // Never more than the book has beyond its part, after its debts at Lighter.
        refundUsdg = Math.min(
            Math.saturatingSub(e.capitalCash + e.boxCash, needCash),
            SignedMath.max(cash - cashIn.toInt256(), 0).toUint256()
        );
        e.asset -= refundAsset;
        uint256 fromBox = Math.min(e.boxCash, refundUsdg);
        e.boxCash -= fromBox;
        e.capitalCash -= refundUsdg - fromBox;
        _add(v, e);
    }

    /// @dev Everything of a book that is USDG, in the vault and at Lighter.
    function _allCash(Book memory b) private pure returns (int256) {
        return b.collateral + b.shortNotional + b.adjustment + b.boxReceivable
            + (b.capitalCash + b.boxCash).toInt256();
    }

    function _add(Book storage to, Book memory from) private {
        to.asset += from.asset;
        to.collateral += from.collateral;
        to.shortSize += from.shortSize;
        to.shortNotional += from.shortNotional;
        to.adjustment += from.adjustment;
        to.capitalCash += from.capitalCash;
        to.boxCash += from.boxCash;
        to.boxReceivable += from.boxReceivable;
    }

    // ---------------------------------------------------------------- the rest

    /// @dev Reports no longer come, so no command can end by itself.
    function _endCommands() private {
        uint256[] storage open = _state().openCommands;
        while (open.length != 0) {
            _closeCommand(open[open.length - 1]);
        }
    }

    /// @dev The fee that was not sent is for every share now. Its money at Lighter is the vault's again,
    /// and its tickets are not filled.
    function _forfeitFee() private {
        VaultState storage s = _state();
        s.vault.collateral += s.feeReceivable.toInt256();
        s.feeReceivable = 0;
        s.feeCash = 0;
        s.feeTickets.head = s.feeTickets.ids.length;
    }
}
