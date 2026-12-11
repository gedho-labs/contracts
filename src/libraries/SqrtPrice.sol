// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Prices of a token in USDG as a Uniswap v3 pool writes them: the square root of token1 for
/// token0 in the smallest units, with 96 fractional bits.
library SqrtPrice {
    /// @dev The lowest and highest price a pool accepts as a limit, just inside those of Uniswap.
    uint160 internal constant MIN = 4_295_128_740;
    uint256 private constant FEE_UNIT = 1e6;
    uint160 internal constant MAX =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;

    /// @notice `usdg` for `units` of `token`, rounded down and kept between MIN and MAX.
    function at(address token, address usdg, uint256 usdgAmount, uint256 units)
        internal
        pure
        returns (uint160)
    {
        (uint256 num, uint256 den) = token < usdg ? (usdgAmount, units) : (units, usdgAmount);
        if (num == 0) return MIN;
        // num / den below 2^64 keeps num * 2^192 / den below 2^256.
        if (den == 0 || num / den >= 1 << 64) return MAX;
        uint256 root = Math.sqrt(Math.mulDiv(num, 1 << 192, den));
        return uint160(Math.min(Math.max(root, MIN), MAX));
    }

    /// @notice The limit of a sale of `token` in a pool with `fee` (hundredths of a basis point) where
    /// one token, after the fee, still pays `price` USDG for 1e18 of it.
    function forSale(address token, address usdg, uint256 price, uint24 fee)
        internal
        pure
        returns (uint160)
    {
        uint256 gross = price > type(uint256).max / FEE_UNIT
            ? type(uint256).max
            : Math.mulDiv(price, FEE_UNIT, FEE_UNIT - fee, Math.Rounding.Ceil);
        return at(token, usdg, gross, 1e18);
    }
}
