// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../types/VaultState.sol";
import {VaultBase} from "./VaultBase.sol";
import {WindDownBase} from "./WindDownBase.sol";
import {WindDownSale} from "./WindDownSale.sol";

/// @notice Third contract of the code of the vault: the wind-down. It holds no money.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract VaultWindDown is WindDownSale {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address vault) VaultBase(a) WindDownBase(vault) {}
}
