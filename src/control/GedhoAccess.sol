// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoAccess, IGedhoControl} from "../interfaces/IGedhoControl.sol";

/// @notice What a contract of a market asks GedhoControl: roles and pause. It keeps no copy of them.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
abstract contract GedhoAccess is IGedhoAccess {
    IGedhoControl internal immutable CONTROL;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IGedhoControl control) {
        CONTROL = control;
    }

    modifier onlyAdmin() {
        if (msg.sender != CONTROL.admin()) revert NotAdmin();
        _;
    }

    modifier onlyGuardianOrAdmin() {
        _onlyGuardianOrAdmin();
        _;
    }

    modifier onlyTimelock24() {
        if (msg.sender != CONTROL.timelock24()) revert NotTimelock();
        _;
    }

    modifier onlyTimelock72() {
        if (msg.sender != CONTROL.timelock72()) revert NotTimelock();
        _;
    }

    modifier whenNotPaused() {
        _requireNotPaused();
        _;
    }

    function _onlyGuardianOrAdmin() internal view {
        if (msg.sender != CONTROL.guardian() && msg.sender != CONTROL.admin()) {
            revert NotGuardianOrAdmin();
        }
    }

    function _requireNotPaused() internal view {
        if (CONTROL.paused()) revert Paused();
    }

    /// @dev Tokens move between users only without a pause. Minting, burning and moves to or from the
    /// vault, the queue or the series of the market always work.
    function _transferAllowed(
        address from,
        address to,
        address vault,
        address queue,
        address series
    ) internal view returns (bool) {
        if (from == address(0) || to == address(0)) return true;
        if (from == vault || from == queue || from == series) return true;
        if (to == vault || to == queue || to == series) return true;
        return !CONTROL.paused();
    }

    function _checkTransfer(address from, address to, address vault, address queue, address series)
        internal
        view
    {
        if (!_transferAllowed(from, to, vault, queue, series)) revert Paused();
    }
}
