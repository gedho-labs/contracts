// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultExtension} from "../interfaces/IGedhoVault.sol";
import {VaultPart} from "./VaultPart.sol";

/// @notice Second contract of the code of the vault: everything that the vault does not answer itself,
/// except the wind-down.
abstract contract ExtensionBase is VaultPart, IVaultExtension {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address vault) VaultPart(vault) {}
}
