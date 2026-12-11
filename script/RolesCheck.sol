// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice The guardian and the team multisig must not share a signer, and must not be one EOA.
library RolesCheck {
    /// @notice The guardian is the team, or they share a signer.
    error GuardianIsTeam();

    function requireSeparate(address guardian, address team) internal view {
        if (guardian == address(0) || team == address(0) || guardian == team) {
            revert GuardianIsTeam();
        }
        if (_has(guardian, team) || _has(team, guardian)) revert GuardianIsTeam();
        address[] memory fromGuardian = _owners(guardian);
        address[] memory fromTeam = _owners(team);
        for (uint256 i; i < fromGuardian.length; ++i) {
            if (_has(team, fromGuardian[i]) || _contains(fromTeam, fromGuardian[i])) {
                revert GuardianIsTeam();
            }
        }
    }

    function _has(address account, address who) private view returns (bool) {
        return _contains(_owners(account), who);
    }

    function _contains(address[] memory owners, address who) private pure returns (bool) {
        for (uint256 i; i < owners.length; ++i) {
            if (owners[i] == who) return true;
        }
        return false;
    }

    function _owners(address account) private view returns (address[] memory owners) {
        if (account.code.length == 0) return owners;
        (bool ok, bytes memory data) = account.staticcall(abi.encodeWithSignature("getOwners()"));
        if (!ok || data.length < 64) return owners;
        owners = abi.decode(data, (address[]));
    }
}
