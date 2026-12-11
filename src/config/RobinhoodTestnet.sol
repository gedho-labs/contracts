// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @title Robinhood Chain testnet constants
/// @notice Chain id and the addresses a market depends on. An address that is address(0) is not
/// published for this chain yet, and an install on this chain stops until it is filled.
library RobinhoodTestnet {
    uint256 internal constant CHAIN_ID = 46_630;

    address internal constant ZK_LIGHTER = address(0);
    address internal constant USDG = address(0);
    address internal constant UNISWAP_V3_FACTORY = address(0);
    address internal constant UNISWAP_V3_SWAP_ROUTER = address(0);
    address internal constant UNISWAP_V3_POSITION_MANAGER = address(0);

    address internal constant WETH = 0x7943e237c7F95DA44E0301572D358911207852Fa;
}
