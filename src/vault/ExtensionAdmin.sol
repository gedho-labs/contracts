// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {Book} from "../types/GedhoTypes.sol";
import {ExtensionLighter} from "./ExtensionLighter.sol";

/// @notice What Admin does.
abstract contract ExtensionAdmin is ExtensionLighter {
    using SafeERC20 for IERC20;

    function seed() external override onlyVault onlyAdmin nonReentrant {
        if (_state().seededAt != 0) revert AlreadySeeded();
        _state().seededAt = uint64(block.timestamp);
        _state().reportedHour = uint64(block.timestamp / P.ROUND_LENGTH * P.ROUND_LENGTH);

        USDG.safeTransferFrom(msg.sender, address(this), SEED_DEPOSIT);
        _sendToLighter(SEED_COLLATERAL);
        _state().lighterAccount = LIGHTER.addressToAccountIndex(address(this));

        Book storage b = _state().vault;
        b.collateral = int256(SEED_COLLATERAL);
        b.capitalCash = SEED_DEPOSIT - SEED_COLLATERAL;
        // 1 USD for one share.
        _mint(P.DEAD, SEED_DEPOSIT * P.SHARE_PRICE_SCALE / P.SHARE_UNIT);
        _recordBook();
    }
}
