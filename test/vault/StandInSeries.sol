// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Series} from "../../src/types/GedhoTypes.sol";

/// @notice Stands for the series contract, as far as the vault reads it.
contract StandInSeries {
    uint256 public currentSeries;
    Series internal _series;

    function open() external {
        ++currentSeries;
        delete _series;
    }

    function settle() external {
        _series.settled = true;
    }

    function seriesInfo(uint256) external view returns (Series memory) {
        return _series;
    }

    /// @dev Number of wind-downs that the vault announced.
    uint256 public windDowns;

    function beginWindDown() external {
        ++windDowns;
    }
}
