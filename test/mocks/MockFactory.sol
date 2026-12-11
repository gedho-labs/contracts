// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MockPool} from "./MockPool.sol";

/// @notice getPool of the Uniswap v3 factory, for the pools the test adds.
contract MockFactory {
    mapping(address tokenA => mapping(address tokenB => mapping(uint24 fee => address))) public
        getPool;

    function addPool(MockPool pool) external {
        (address a, address b, uint24 fee) = (pool.token0(), pool.token1(), pool.fee());
        getPool[a][b][fee] = address(pool);
        getPool[b][a][fee] = address(pool);
    }
}
