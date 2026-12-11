// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";

/// @notice FV of packs. A split locks FV rounded up, so whole packs of some FV round down.
library PackMath {
    /// @notice FV that `packs` lock.
    function sharesFor(uint256 packs, uint256 sharesPerPack) internal pure returns (uint256) {
        return Math.mulDiv(sharesPerPack, packs, P.SHARE_UNIT, Math.Rounding.Ceil);
    }

    /// @notice The most packs whose FV is not above `shares`. With whole units of FV, rounding the
    /// packs down is enough: sharesFor of them is at most `shares`.
    function packsIn(uint256 shares, uint256 sharesPerPack) internal pure returns (uint256) {
        return Math.mulDiv(shares, P.SHARE_UNIT, sharesPerPack);
    }
}
