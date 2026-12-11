// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {BookMath} from "../libraries/BookMath.sol";
import {Book, WithdrawalTicket} from "../types/GedhoTypes.sol";
import {ExtensionBase} from "./ExtensionBase.sol";

/// @notice What only the app and the indexer read, and the event of the status for them.
abstract contract ExtensionViews is ExtensionBase {
    using BookMath for Book;

    function fees()
        external
        view
        override
        onlyVault
        returns (uint256 cash, uint256 receivable, int256 peak)
    {
        return (_state().feeCash, _state().feeReceivable, _state().feePeak);
    }

    function effectiveSupply() external view override onlyVault returns (uint256) {
        return _effectiveSupply();
    }

    function equity() external view override onlyVault returns (int256) {
        return _state().vault.equity(_lastPrice(), VALUE_SCALE);
    }

    function marginRatio() external view override onlyVault returns (int256) {
        return _state().vault.marginRatio(_lastPrice(), VALUE_SCALE);
    }

    function referencePrice() external view override onlyVault returns (uint256) {
        return _state().vault.referencePrice(VALUE_SCALE);
    }

    function roundBooks()
        external
        view
        override
        onlyVault
        returns (Book memory entry, Book memory leaving)
    {
        return (_state().entry, _state().leaving);
    }

    function ticket(uint256 ticketId)
        external
        view
        override
        onlyVault
        returns (WithdrawalTicket memory)
    {
        return _state().ticket[ticketId];
    }

    function totalSent() external view override onlyVault returns (uint256) {
        return _state().totalSent;
    }

    function totalReceived() external view override onlyVault returns (uint256) {
        return _state().totalReceived;
    }

    function lighterAccount() external view override onlyVault returns (uint48) {
        return _state().lighterAccount;
    }

    function lostShortAt() external view override onlyVault returns (uint64) {
        return _state().lostShortAt;
    }

    function positionHeldSince() external view override onlyVault returns (uint64) {
        return _state().positionHeldSince;
    }

    function codec() external view override onlyVault returns (address) {
        return _state().codec;
    }

    /// @dev For the indexer, after a status changed by time or price.
    function poke() external override onlyVault {
        emit StatusChanged(_status(), _state().baseStatus, _holdReasons());
    }
}
