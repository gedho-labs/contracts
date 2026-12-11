// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice The part of the Uniswap v3 factory interface that Gedho uses.
interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);

    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool);
}

/// @notice Shared by SwapRouter02 and the NonfungiblePositionManager.
interface IUniswapV3Periphery {
    function factory() external view returns (address);

    function WETH9() external view returns (address);
}

/// @notice The exact input swap of SwapRouter02. Unlike the first SwapRouter it takes no deadline.
interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);

    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params)
        external
        payable
        returns (uint256 amountIn);
}

/// @notice Called by a pool during a swap, to be paid.
interface IUniswapV3SwapCallback {
    /// @param amount0Delta Token0 the pool receives when positive, and pays when negative.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data)
        external;
}

/// @notice The part of a Uniswap v3 pool that Gedho uses.
interface IUniswapV3Pool {
    /// @notice Sets the first price. Fails when the pool has one.
    function initialize(uint160 sqrtPriceX96) external;

    /// @notice Liquidity at the price now.
    function liquidity() external view returns (uint128);

    /// @param amountSpecified Exact input when positive, exact output when negative.
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);

    function token0() external view returns (address);

    function token1() external view returns (address);

    /// @notice In hundredths of a bip.
    function fee() external view returns (uint24);

    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidity);
}
