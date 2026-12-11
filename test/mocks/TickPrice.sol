// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Uniswap v3 ticks. Price = 1.0001^tick, token1 for token0. Prices are square roots with 96
/// fractional bits. Slow, for tests.
library TickPrice {
    int24 internal constant MAX = 443_636;

    function sqrtAt(int24 tick) internal pure returns (uint160) {
        require(tick >= -MAX && tick <= MAX, "tick");
        uint256 steps = uint24(tick < 0 ? -tick : tick);
        uint256 ratio = 1 << 128;
        uint256 base = (uint256(10_001) << 128) / 10_000;
        while (steps != 0) {
            if (steps & 1 == 1) ratio = Math.mulDiv(ratio, base, 1 << 128);
            steps >>= 1;
            if (steps != 0) base = Math.mulDiv(base, base, 1 << 128);
        }
        if (tick < 0) ratio = type(uint256).max / ratio;
        return uint160(Math.sqrt(ratio << 64));
    }

    /// @notice Largest tick whose price is not above `sqrtPrice`.
    function tickAt(uint160 sqrtPrice) internal pure returns (int24 low) {
        low = -MAX;
        int24 high = MAX;
        while (low < high) {
            int24 middle = low + (high - low + 1) / 2;
            if (sqrtAt(middle) <= sqrtPrice) low = middle;
            else high = middle - 1;
        }
    }

    /// @param usd USDG for one token with 18 decimals, 8 decimals.
    /// @param usdgIsToken1 Whether USDG is token1 of the pool.
    function sqrtOf(uint256 usd, bool usdgIsToken1) internal pure returns (uint160) {
        return uint160(
            Math.sqrt(
                usdgIsToken1 ? Math.mulDiv(usd, 1 << 192, 1e20) : Math.mulDiv(1e20, 1 << 192, usd)
            )
        );
    }

    /// @notice The opposite of sqrtOf.
    function usdOf(uint160 sqrtPrice, bool usdgIsToken1) internal pure returns (uint256) {
        uint256 ratio = Math.mulDiv(sqrtPrice, sqrtPrice, 1 << 64); // 128 fractional bits
        return
            usdgIsToken1 ? Math.mulDiv(ratio, 1e20, 1 << 128) : Math.mulDiv(1e20, 1 << 128, ratio);
    }
}
