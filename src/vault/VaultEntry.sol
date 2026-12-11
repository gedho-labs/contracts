// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {
    ERC20PermitUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IVaultMain} from "../interfaces/IGedhoVault.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {EntryMath} from "../libraries/EntryMath.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Book, Command, CommandKind, Status, WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultStatus} from "./VaultStatus.sol";

/// @notice Deposits of a round become a position in their own book, and then join the vault.
abstract contract VaultEntry is VaultStatus, IVaultMain {
    using StatusRules for Status;
    using BookMath for Book;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    function nonces(address owner)
        public
        view
        override(ERC20PermitUpgradeable, IERC20Permit)
        returns (uint256)
    {
        return super.nonces(owner);
    }

    function beginEntry(uint64 roundHour, uint256 usdg, uint256 asset)
        external
        override
        onlyQueue
        nonReentrant
        returns (uint256 commandId, uint256 value, uint256 price)
    {
        if (_state().entryCommand != 0) revert RoundOpen(_state().entryHour);
        uint256 chainlink = _goodPrice();
        price = Math.min(chainlink, _poolPrice());
        Book memory v = _state().vault;
        if (_status() != Status.Normal || price == 0 || v.shortSize == 0) return (0, 0, 0);
        if (_vaultCommand() != 0) return (0, 0, 0);
        int256 total = v.nav(chainlink, VALUE_SCALE);
        if (total <= 0 || v.equity(chainlink, VALUE_SCALE) + v.capitalCash.toInt256() <= 0) {
            return (0, 0, 0);
        }

        (uint256 usdgIn, uint256 assetIn) = _receive(usdg, asset);
        value = usdgIn + Math.mulDiv(assetIn, price, VALUE_SCALE, Math.Rounding.Ceil);
        Command memory c;
        (c.size, c.sellsAsset, c.assetLimit) = EntryMath.plan(
            v,
            uint256(total),
            value,
            usdgIn,
            assetIn,
            chainlink,
            VALUE_SCALE,
            LOT,
            SWAP_TOLERANCE_BPS
        );
        if (c.size == 0) {
            _giveBack(usdgIn, assetIn);
            return (0, 0, 0);
        }
        c.kind = CommandKind.Entry;
        c.opensShort = true;
        c.issuedAt = uint64(block.timestamp);
        c.deadline = roundHour + uint64(P.ROUND_ORDER_DEADLINE);
        commandId = _issueCommand(c);

        Book storage e = _state().entry;
        e.asset = assetIn;
        e.capitalCash = usdgIn;
        _state().entryCommand = commandId;
        _state().entryHour = roundHour;
        _state().entryPrice = price;
        emit EntryStarted(roundHour, usdgIn, assetIn, value);

        // depositCollateral() sends the collateral, so that a refusal of Lighter never stops a round.
        emit RoundBooksUpdated(e, _state().leaving);
    }

    function finalizeEntry(uint64 roundHour)
        external
        override
        onlyQueue
        nonReentrant
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset)
    {
        uint256 commandId = _state().entryCommand;
        if (commandId == 0 || _state().entryHour != roundHour) revert CommandUnknown(commandId);
        Command memory c = _state().command[commandId];
        if (!c.reported) revert CommandNotReported(commandId);
        Status current = _status();
        current.requireNormalNoShortOrEmergency();

        uint256 before = _statusWord();
        uint256 inVault;
        uint256 atLighter;
        if (_state().entry.shortSize == 0) {
            (refundAsset, inVault, atLighter) = EntryMath.refund(_state(), VALUE_SCALE);
        } else {
            // The short is closed again first, and then everything is refunded.
            if (current == Status.Emergency) revert StatusForbids(current);
            uint256 other = _vaultCommand();
            if (other != 0) revert CommandOpen(other);
            // After a while the entry is final with the asset it has, and an alignment repairs it.
            bool patient = _state().vault.shortSize != 0
                && block.timestamp <= c.deadline + P.ENTRY_ASSET_PATIENCE;
            (shares, refundAsset, inVault, atLighter) = EntryMath.joinVault(
                _state(), _goodPrice(), _effectiveSupply(), VALUE_SCALE, patient ? LOT : 0
            );
        }

        delete _state().entry;
        delete _state().entryCommand;
        delete _state().entryHour;
        delete _state().entryPrice;
        _closeCommand(commandId);
        refundUsdg = inVault + atLighter;
        if (atLighter != 0) _askForQueue(WithdrawalPurpose.EntryRefund, roundHour, atLighter);
        if (shares != 0) _mint(QUEUE, shares);
        emit EntryFinished(roundHour, shares, refundUsdg, refundAsset);
        emit RoundBooksUpdated(_state().entry, _state().leaving);
        _recordBook();
        // With an exit in the same round the position is judged once both books joined the vault, so
        // the exit does not find the vault held by the entry.
        if (_state().exitCommand == 0 || _state().exitHour != roundHour) _judge();
        _statusChanged(before);
        _giveBack(inVault, refundAsset);
    }

    /// @dev Books what arrived, not what was asked for.
    function _receive(uint256 usdg, uint256 asset)
        private
        returns (uint256 usdgIn, uint256 assetIn)
    {
        uint256 usdgBefore = USDG.balanceOf(address(this));
        uint256 assetBefore = ASSET.balanceOf(address(this));
        if (usdg != 0) USDG.safeTransferFrom(QUEUE, address(this), usdg);
        if (asset != 0) ASSET.safeTransferFrom(QUEUE, address(this), asset);
        usdgIn = USDG.balanceOf(address(this)) - usdgBefore;
        assetIn = ASSET.balanceOf(address(this)) - assetBefore;
    }

    function _giveBack(uint256 usdg, uint256 asset) private {
        if (usdg != 0) USDG.safeTransfer(QUEUE, usdg);
        if (asset != 0) ASSET.safeTransfer(QUEUE, asset);
    }
}
