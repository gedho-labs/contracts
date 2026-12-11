// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";

contract RobinhoodChainTest is Test {
    function test_chainId() public pure {
        assertEq(RobinhoodChain.CHAIN_ID, 4663);
    }

    function test_addressesAreSetAndDistinct() public pure {
        address[5] memory list = [
            RobinhoodChain.ZK_LIGHTER,
            RobinhoodChain.USDG,
            RobinhoodChain.UNISWAP_V3_FACTORY,
            RobinhoodChain.UNISWAP_V3_SWAP_ROUTER,
            RobinhoodChain.UNISWAP_V3_POSITION_MANAGER
        ];
        for (uint256 i; i < list.length; ++i) {
            assertNotEq(list[i], address(0));
            for (uint256 j = i + 1; j < list.length; ++j) {
                assertNotEq(list[i], list[j]);
            }
        }
    }
}
