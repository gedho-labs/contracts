// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultBase} from "../../src/vault/VaultBase.sol";
import {WindDownBase} from "../../src/vault/WindDownBase.sol";
import {WindDownSale} from "../../src/vault/WindDownSale.sol";

/// @notice The code of the wind-down of VaultSize, measured the same way.
/// @dev For the validator of OpenZeppelin: `initialize` is in VaultMain (the vault runs it for this code),
/// and the libraries of the vault are deployed on their own and keep no data.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract WindDownSize is WindDownSale {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address vault) VaultBase(a) WindDownBase(vault) {}
}
