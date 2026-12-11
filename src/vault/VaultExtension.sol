// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../types/VaultState.sol";
import {ExtensionBase} from "./ExtensionBase.sol";
import {ExtensionRepair} from "./ExtensionRepair.sol";
import {VaultBase} from "./VaultBase.sol";

/// @notice Second contract of the code of the vault. It holds no money.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract VaultExtension is ExtensionRepair {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address vault) VaultBase(a) ExtensionBase(vault) {}
}
