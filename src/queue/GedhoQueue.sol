// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {QueueAddresses} from "../types/QueueState.sol";
import {QueueBase} from "./QueueBase.sol";
import {QueueExits} from "./QueueExits.sol";

/// @notice The queue of one market. It runs behind a UUPS proxy.
/// @custom:oz-upgrades-unsafe-allow missing-initializer
contract GedhoQueue is QueueExits {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(QueueAddresses memory a) QueueBase(a) {}
}
