// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {RobinhoodTestnet} from "../../src/config/RobinhoodTestnet.sol";

contract RobinhoodTestnetTest is Test {
    function test_chainId() public pure {
        assertEq(RobinhoodTestnet.CHAIN_ID, 46_630);
    }

    function test_differsFromMainnet() public pure {
        assertNotEq(RobinhoodTestnet.CHAIN_ID, RobinhoodChain.CHAIN_ID);
        assertNotEq(RobinhoodTestnet.WETH, address(0));
    }
}
