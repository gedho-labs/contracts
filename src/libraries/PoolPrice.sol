// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice USD price of the asset from a tick of its Uniswap v3 pool with USDG. A tick is a price of
/// 1.0001^tick, token1 for token0, in the smallest units of both tokens.
library PoolPrice {
    uint256 private constant Q128 = 1 << 128;
    /// @dev Ticks of Uniswap v3 lie within ±887,272.
    uint256 private constant MAX_TICK = 887_272;

    /// @notice Average tick of the pool over `window` seconds, rounded down, as the oracle library of
    /// Uniswap computes it.
    function meanTick(int56 cumulativeBefore, int56 cumulativeNow, uint32 window)
        internal
        pure
        returns (int24)
    {
        int56 delta = cumulativeNow - cumulativeBefore;
        int56 tick = delta / int56(uint56(window));
        if (delta < 0 && delta % int56(uint56(window)) != 0) --tick;
        return int24(tick);
    }

    /// @notice USD for one whole asset at `tick`, 8 decimals. Zero outside the ticks of Uniswap.
    /// @param assetIsToken0 Whether the asset is token0 of the pool.
    /// @param scale `valueScale`: USDG = asset × price / scale.
    function usdAt(int24 tick, bool assetIsToken0, uint256 scale) internal pure returns (uint256) {
        uint256 steps = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        if (steps > MAX_TICK) return 0;
        // 1.0001^-steps. With the asset as token0 the price is the ratio of the tick, else its inverse.
        uint256 ratio = _inverseRatio(steps);
        if (ratio == 0) return 0;
        return (tick <= 0) == assetIsToken0
            ? Math.mulDiv(ratio, scale, Q128)
            : Math.mulDiv(scale, Q128, ratio);
    }

    /// @dev 1.0001^-steps with 128 fractional bits, by squaring. Every factor is at most one, so no
    /// product overflows. Each product is rounded down by at most 2^-128; the smallest factor,
    /// 1.0001^-524288, is about 2^-76, so the error stays below 1e-15 of the result.
    function _inverseRatio(uint256 steps) private pure returns (uint256 ratio) {
        ratio = Q128;
        uint256 base = Q128 * 10_000 / 10_001;
        while (steps != 0) {
            if (steps & 1 != 0) ratio = ratio * base >> 128;
            steps >>= 1;
            if (steps != 0) base = base * base >> 128;
        }
    }
}
