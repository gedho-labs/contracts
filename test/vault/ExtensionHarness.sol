// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {HoldReason} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ExtensionBase} from "../../src/vault/ExtensionBase.sol";
import {ExtensionRepair} from "../../src/vault/ExtensionRepair.sol";
import {VaultBase} from "../../src/vault/VaultBase.sol";
import {VaultHooks} from "./VaultHooks.sol";

/// @notice The extension of VaultHarness. ExtensionSize measures it without the hooks.
contract ExtensionHarness is ExtensionRepair, VaultHooks {
    constructor(VaultAddresses memory a, address vault) VaultBase(a) ExtensionBase(vault) {}

    // The same as in VaultHarness, on the same storage.
    function _goodPrice() internal view override returns (uint256) {
        return realPrice ? super._goodPrice() : goodPrice;
    }

    /// @dev The good price, unless a test set another.
    function _poolPrice() internal view override returns (uint256) {
        if (realPrice) return super._poolPrice();
        return poolPriceSet ? poolPrice : goodPrice;
    }

    /// @dev Suites without reports do not count lateness.
    function _holdReasons() internal view override returns (uint256 reasons) {
        reasons = super._holdReasons();
        if (!latenessCounts) reasons &= ~HoldReason.REPORT_LATE;
    }

    function _needReset() internal virtual override {
        super._needReset();
        readyForSeries_ = false;
    }

    function _reservedCapital() internal view override returns (uint256) {
        return Math.max(super._reservedCapital(), reservedCapital);
    }

    function _requireDepositAllowed() internal view override {
        if (depositForbidden) revert StatusForbids(_state().baseStatus);
        if (realRules) super._requireDepositAllowed();
    }
}
