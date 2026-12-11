// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Series} from "./GedhoTypes.sol";

/// @notice Everything the series contract stores.
struct SeriesState {
    /// @dev Number of series so far. The last one is the current one, also after its settlement.
    uint256 currentSeries;
    mapping(uint256 seriesId => Series) series;
    /// @dev Fix and Yield that each owner redeemed in a wind-down, and what it was paid.
    mapping(uint256 seriesId => mapping(address owner => WindDownRedemption)) windDown;
}

/// @notice Fix and Yield of one owner that a wind-down took, and what they were paid so far.
struct WindDownRedemption {
    uint256 fix;
    uint256 yield;
    uint256 usdg;
    uint256 asset;
}
