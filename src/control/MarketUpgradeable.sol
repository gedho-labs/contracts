// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoAccess} from "./GedhoAccess.sol";
import {GedhoUpgradeable} from "./GedhoUpgradeable.sol";

/// @notice A contract of a market upgrades through the 72 hour timelock of GedhoControl.
abstract contract MarketUpgradeable is GedhoAccess, GedhoUpgradeable {
    function _timelock72() internal view override returns (address) {
        return CONTROL.timelock72();
    }
}
