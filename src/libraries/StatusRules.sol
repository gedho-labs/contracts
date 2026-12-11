// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors} from "../interfaces/IGedhoVault.sol";
import {Status} from "../types/GedhoTypes.sol";

/// @notice The statuses that allow a step, written once for every contract. Each one fails with
/// `StatusForbids`. The pause of GedhoControl is a separate check.
library StatusRules {
    /// @dev Opening a series.
    function requireNormal(Status s) internal pure {
        if (s != Status.Normal) revert IVaultErrors.StatusForbids(s);
    }

    /// @dev Opening the short again.
    function requireNoShort(Status s) internal pure {
        if (s != Status.NoShort) revert IVaultErrors.StatusForbids(s);
    }

    /// @dev Rounds, exits and settlement: the short is either right or gone.
    function requireNormalOrNoShort(Status s) internal pure {
        if (s != Status.Normal && s != Status.NoShort) revert IVaultErrors.StatusForbids(s);
    }

    /// @dev Finishing a round that already traded, also in an emergency.
    function requireNormalNoShortOrEmergency(Status s) internal pure {
        if (s != Status.Normal && s != Status.NoShort && s != Status.Emergency) {
            revert IVaultErrors.StatusForbids(s);
        }
    }

    /// @dev Everything until the wind-down.
    function requireNotWindDown(Status s) internal pure {
        if (s == Status.WindDown) revert IVaultErrors.StatusForbids(s);
    }
}
