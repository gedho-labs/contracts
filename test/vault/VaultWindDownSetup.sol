// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInSeries} from "./StandInSeries.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

/// @notice The vault of VaultEntrySetup with a series that hears of the wind-down. No round is open.
abstract contract VaultWindDownSetup is VaultEntrySetup {
    StandInSeries internal series;

    function _addresses() internal override returns (VaultAddresses memory a) {
        series = new StandInSeries();
        a = super._addresses();
        a.series = address(series);
    }

    function _lighterStops() internal {
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
    }

    /// @dev The first moment after 14 days without a report.
    function _silent() internal view returns (uint256) {
        return vault.seededAt() / 1 hours * 1 hours + P.WIND_DOWN_AFTER + 1;
    }

    /// @dev Started by anyone after 14 days without a report.
    function _windDown() internal {
        vm.warp(_silent());
        vm.prank(stranger);
        vault.startWindDown();
    }
}
