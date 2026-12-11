// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice What Fix and Yield of one series are worth. Values are USD with 18 decimals for one pack.
library ReferenceSeries {
    struct Series {
        uint256 sharesPerPack;
        int256 indexAtOpen;
    }

    function open(uint256 sharePrice, int256 index) internal pure returns (Series memory) {
        return Series(1e36 / sharePrice, index);
    }

    function sharesFor(Series memory s, uint256 packs) internal pure returns (uint256) {
        return Math.ceilDiv(s.sharesPerPack * packs, 1e18);
    }

    function values(Series memory s, uint256 sharePrice, int256 index)
        internal
        pure
        returns (uint256 pack, uint256 fix, uint256 yield)
    {
        pack = s.sharesPerPack * sharePrice / 1e18;
        if (index > s.indexAtOpen) {
            yield = uint256(index - s.indexAtOpen) * s.sharesPerPack / 1e18;
        }
        if (yield > pack) yield = pack;
        fix = pack - yield;
    }
}
