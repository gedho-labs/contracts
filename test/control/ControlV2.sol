// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoControl} from "../../src/control/GedhoControl.sol";

/// @notice The next version of GedhoControl, with nothing else changed.
contract ControlV2 is GedhoControl {
    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice Code that says it was built for something else.
contract OtherControl is ControlV2 {
    function fingerprint() public pure override returns (bytes32) {
        return keccak256("other");
    }
}
