// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {VaultBooks} from "./VaultBooks.sol";

/// @notice Commands that the codec builds. The codec can be replaced, so nothing of it is trusted.
abstract contract VaultLighter is VaultBooks {
    using Address for address;

    function _sendCommand(bytes memory data) internal {
        (address target, bool ok, bytes memory result) = _callLighter(data);
        target.verifyCallResultFromTarget(ok, result);
    }

    /// @dev Lighter can change and the vault cannot, so here its refusal does not stop the vault.
    /// @return accepted False when Lighter refused the command. Nothing happened then.
    function _trySendCommand(bytes memory data) internal returns (bool accepted) {
        (address target, bool ok,) = _callLighter(data);
        return ok && target.code.length != 0;
    }

    /// @dev The command may not touch a contract that holds money or rights of the vault, and may not
    /// cost the vault anything.
    function _callLighter(bytes memory data)
        private
        returns (address target, bool ok, bytes memory result)
    {
        target = ILighterCodec(_state().codec).target();
        if (_isForbidden(target)) revert CodecMisbehaved();
        uint256 usdg = USDG.balanceOf(address(this));
        uint256 asset = ASSET.balanceOf(address(this));
        (ok, result) = target.call(data);
        if (USDG.balanceOf(address(this)) < usdg || ASSET.balanceOf(address(this)) < asset) {
            revert CodecMisbehaved();
        }
    }

    function _isForbidden(address target) private view returns (bool) {
        if (target == address(USDG) || target == address(ASSET)) return true;
        if (target == address(this) || target == QUEUE) return true;
        if (target == SERIES || target == ORACLE) return true;
        if (target == POOL || target == SWAP_ROUTER) return true;
        if (target == POOL_FACTORY || target == POSITION_MANAGER) return true;
        // The roles: the vault never calls them, so a codec cannot act for the vault there.
        if (target == address(CONTROL) || target == CONTROL.treasury()) return true;
        if (target == CONTROL.timelock24() || target == CONTROL.timelock72()) return true;
        return target == CONTROL.timelock7d();
    }
}
