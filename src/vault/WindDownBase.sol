// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultWindDown} from "../interfaces/IGedhoVault.sol";
import {VaultPart} from "./VaultPart.sol";

/// @notice Third contract of the code of the vault: the wind-down.
abstract contract WindDownBase is VaultPart, IVaultWindDown {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address vault) VaultPart(vault) {}
}
