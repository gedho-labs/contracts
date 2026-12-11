// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";

/// @notice The only check of an upgrade: the 72 hour timelock, a higher version, the same fingerprint.
abstract contract GedhoUpgradeable is Initializable, UUPSUpgradeable, IGedhoUpgradeable {
    /// @dev The implementation itself is never initialized.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function version() public pure virtual override returns (uint256);

    function fingerprint() public view virtual override returns (bytes32);

    function _timelock72() internal view virtual returns (address);

    function _authorizeUpgrade(address implementation) internal virtual override {
        if (msg.sender != _timelock72()) revert NotTimelock();
        uint256 next = IGedhoUpgradeable(implementation).version();
        if (next <= version()) revert VersionNotHigher(version(), next);
        if (IGedhoUpgradeable(implementation).fingerprint() != fingerprint()) {
            revert WrongFingerprint(implementation);
        }
    }
}
