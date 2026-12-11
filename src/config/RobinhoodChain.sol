// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @title Robinhood Chain constants
/// @notice Chain id and addresses of the contracts every market depends on. Those of one market are in
/// its file.
/// @dev Checked by test/fork/RobinhoodChain.fork.t.sol. Check again before any deployment.
library RobinhoodChain {
    uint256 internal constant CHAIN_ID = 4663;

    address internal constant ZK_LIGHTER = 0x94bAB9693Ba2f6358507eFfcbd372b0660AFfF9d;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant UNISWAP_V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address internal constant UNISWAP_V3_SWAP_ROUTER = 0xCaf681a66D020601342297493863E78C959E5cb2;
    address internal constant UNISWAP_V3_POSITION_MANAGER =
        0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;

    uint8 internal constant USDG_DECIMALS = 6;
    uint8 internal constant CHAINLINK_DECIMALS = 8;
}
