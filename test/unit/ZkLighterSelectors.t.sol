// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";

/// @notice The selectors of the commands were read from the deployed Lighter contract.
contract ZkLighterSelectorsTest is Test {
    function test_selectors() public pure {
        assertEq(IZkLighter.deposit.selector, bytes4(0x8a857083));
        assertEq(IZkLighter.changePubKey.selector, bytes4(0x17010c68));
        assertEq(IZkLighter.createOrder.selector, bytes4(0x3c40c676));
        assertEq(IZkLighter.cancelAllOrders.selector, bytes4(0xa4b6f756));
        assertEq(IZkLighter.withdraw.selector, bytes4(0xd20191bd));
        assertEq(IZkLighter.withdrawPendingBalance.selector, bytes4(0x2f25807e));
        assertEq(IZkLighter.getPendingBalance.selector, bytes4(0xd1cbc64f));
        assertEq(IZkLighter.addressToAccountIndex.selector, bytes4(0xabf6a038));
    }
}
