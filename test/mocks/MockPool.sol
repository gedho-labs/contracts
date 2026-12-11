// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {TickPrice} from "./TickPrice.sol";

interface IPoolCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data)
        external;
}

/// @notice Uniswap v3 pool with the same liquidity at every price. Swaps move the price, stop at a
/// limit, and pay a fee. The test can set the price and the liquidity, and make swaps fail.
/// @dev The tokens it pays out must be minted to it.
contract MockPool {
    struct Observation {
        uint32 time;
        int24 tick;
        int56 cumulative;
    }

    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    address public immutable USDG;

    uint128 public liquidity;
    bool public failing;
    /// @dev Places for observations that are in use. The pool asked for 10,000.
    uint16 public cardinality = 10_000;
    uint160 private _sqrtPrice;
    Observation[] private _observations;

    /// @param usd USDG for one token with 18 decimals, 8 decimals. It counts for the last hour.
    constructor(address token, address usdg, uint24 fee_, uint256 usd, uint128 liquidity_) {
        (token0, token1) = token < usdg ? (token, usdg) : (usdg, token);
        fee = fee_;
        USDG = usdg;
        liquidity = liquidity_;
        _sqrtPrice = TickPrice.sqrtOf(usd, usdg == token1);
        _observations.push(
            Observation(uint32(block.timestamp - 1 hours), TickPrice.tickAt(_sqrtPrice), 0)
        );
    }

    function setPrice(uint256 usd) external {
        _move(TickPrice.sqrtOf(usd, USDG == token1));
    }

    function setLiquidity(uint128 liquidity_) external {
        liquidity = liquidity_;
    }

    function setCardinality(uint16 cardinality_) external {
        cardinality = cardinality_;
    }

    function setFailing(bool failing_) external {
        failing = failing_;
    }

    /// @notice USDG for one token with 18 decimals, 8 decimals.
    function price() external view returns (uint256) {
        return TickPrice.usdOf(_sqrtPrice, USDG == token1);
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (_sqrtPrice, TickPrice.tickAt(_sqrtPrice), 0, cardinality, 10_000, 0, true);
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidity)
    {
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidity = new uint160[](secondsAgos.length);
        for (uint256 i; i < secondsAgos.length; ++i) {
            tickCumulatives[i] = _cumulativeAt(uint32(block.timestamp) - secondsAgos[i]);
        }
    }

    /// @notice Only with an exact input, `amountSpecified` above zero.
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1) {
        require(!failing, "failing");
        require(amountSpecified > 0, "exact input only");
        require(
            sqrtPriceLimitX96 > 0
                && (zeroForOne ? sqrtPriceLimitX96 < _sqrtPrice : sqrtPriceLimitX96 > _sqrtPrice),
            "SPL"
        );
        (uint256 paid, uint256 received, uint160 next) =
            _quote(zeroForOne, uint256(amountSpecified), sqrtPriceLimitX96);
        _move(next);
        (amount0, amount1) =
            zeroForOne ? (int256(paid), -int256(received)) : (-int256(received), int256(paid));

        (address input, address output) = zeroForOne ? (token0, token1) : (token1, token0);
        IERC20(output).transfer(recipient, received);
        uint256 before = IERC20(input).balanceOf(address(this));
        IPoolCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(input).balanceOf(address(this)) >= before + paid, "IIA");
    }

    function _quote(bool zeroForOne, uint256 amount, uint160 limit)
        private
        view
        returns (uint256 paid, uint256 received, uint160 next)
    {
        uint256 from = _sqrtPrice;
        uint256 l = uint256(liquidity) << 96;
        if (l == 0) return (0, 0, limit);
        uint256 net = Math.mulDiv(amount, 1e6 - fee, 1e6);
        uint256 to = zeroForOne
            ? Math.mulDiv(l, from, l + net * from, Math.Rounding.Ceil)
            : from + (net << 96) / liquidity;
        paid = amount;
        if (zeroForOne ? to < limit : to > limit) {
            to = limit;
            net = zeroForOne
                ? Math.ceilDiv(Math.mulDiv(l, from - to, from, Math.Rounding.Ceil), to)
                : Math.mulDiv(liquidity, to - from, 1 << 96, Math.Rounding.Ceil);
            paid = Math.mulDiv(net, 1e6, 1e6 - fee, Math.Rounding.Ceil);
        }
        received = zeroForOne
            ? Math.mulDiv(liquidity, from - to, 1 << 96)
            : Math.mulDiv(l, to - from, to) / from;
        next = uint160(to);
    }

    function _move(uint160 sqrtPrice) private {
        _sqrtPrice = sqrtPrice;
        uint32 time = uint32(block.timestamp);
        _observations.push(Observation(time, TickPrice.tickAt(sqrtPrice), _cumulativeAt(time)));
    }

    function _cumulativeAt(uint32 time) private view returns (int56) {
        uint256 i = _observations.length;
        while (i > 0 && _observations[i - 1].time > time) --i;
        require(i > 0, "OLD");
        Observation storage o = _observations[i - 1];
        return o.cumulative + int56(o.tick) * int56(uint56(time - o.time));
    }
}
