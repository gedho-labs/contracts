// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultBase} from "../../src/vault/VaultBase.sol";
import {VaultMain} from "../../src/vault/VaultMain.sol";

/// @notice The vault as far as it is written, without anything for tests, so that VaultCodeSize.t.sol
/// measures it. The parts that do not exist yet are the smallest they can be.
/// @dev For the validator of OpenZeppelin: `initialize` is in VaultMain, and the libraries of the vault are
/// deployed on their own and keep no data.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract VaultSize is VaultMain {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultBase(a)
        VaultMain(extension, windDown)
    {}
}
