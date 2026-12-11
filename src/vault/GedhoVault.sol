// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VaultAddresses} from "../types/VaultState.sol";
import {VaultBase} from "./VaultBase.sol";
import {VaultMain} from "./VaultMain.sol";

/// @notice The vault that holds the money and the FV token. It runs behind a UUPS proxy.
/// @custom:oz-upgrades-unsafe-allow missing-initializer external-library-linking
contract GedhoVault is VaultMain {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultBase(a)
        VaultMain(extension, windDown)
    {}
}
