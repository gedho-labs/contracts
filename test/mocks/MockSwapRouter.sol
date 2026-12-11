// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IPoolCallback, MockPool} from "./MockPool.sol";
import {TickPrice} from "./TickPrice.sol";

/// @notice The exact input swap of SwapRouter02, for the pools the test adds. Like there, a swap that
/// moves no tokens fails.
contract MockSwapRouter is IPoolCallback {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    mapping(bytes32 key => MockPool) private _pools;
    /// @notice As SwapRouter02 names it; the vault checks it against its own.
    address public factory;

    function setFactory(address factory_) external {
        factory = factory_;
    }

    function addPool(MockPool pool) external {
        _pools[_key(pool.token0(), pool.token1(), pool.fee())] = pool;
    }

    function exactInputSingle(ExactInputSingleParams calldata p)
        external
        payable
        returns (uint256 amountOut)
    {
        MockPool pool = _pools[_key(p.tokenIn, p.tokenOut, p.fee)];
        bool zeroForOne = p.tokenIn < p.tokenOut;
        uint160 limit = p.sqrtPriceLimitX96;
        if (limit == 0) limit = TickPrice.sqrtAt(zeroForOne ? -TickPrice.MAX : TickPrice.MAX);
        (int256 amount0, int256 amount1) = pool.swap(
            p.recipient, zeroForOne, int256(p.amountIn), limit, abi.encode(p.tokenIn, msg.sender)
        );
        amountOut = uint256(-(zeroForOne ? amount1 : amount0));
        require(amountOut >= p.amountOutMinimum, "Too little received");
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external {
        require(amount0 > 0 || amount1 > 0, "no swap");
        (address token, address payer) = abi.decode(data, (address, address));
        MockPool pool = MockPool(msg.sender);
        require(
            address(_pools[_key(pool.token0(), pool.token1(), pool.fee())]) == msg.sender, "pool"
        );
        uint256 amount = uint256(amount0 > 0 ? amount0 : amount1);
        IERC20(token).transferFrom(payer, msg.sender, amount);
    }

    function _key(address a, address b, uint24 fee) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b, fee)) : keccak256(abi.encode(b, a, fee));
    }
}
