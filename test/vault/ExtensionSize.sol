// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ExtensionBase} from "../../src/vault/ExtensionBase.sol";
import {ExtensionRepair} from "../../src/vault/ExtensionRepair.sol";
import {VaultBase} from "../../src/vault/VaultBase.sol";

/// @notice The extension of VaultSize, measured the same way.
/// @dev For the validator of OpenZeppelin: `initialize` is in VaultMain (the vault runs it for the extension), and the libraries of the vault are
/// deployed on their own and keep no data.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract ExtensionSize is ExtensionRepair {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address vault) VaultBase(a) ExtensionBase(vault) {}
}
