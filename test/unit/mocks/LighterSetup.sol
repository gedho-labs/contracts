// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MockLighter} from "../../mocks/MockLighter.sol";
import {MockToken} from "../../mocks/MockToken.sol";

/// @notice This contract owns an account with 500 USDG. ETH is at 1,600 USD.
abstract contract LighterSetup is Test {
    uint16 internal constant USDG_ASSET = 3;
    uint8 internal constant ROUTE = 0;
    uint32 internal constant PRICE = 160_000;

    MockToken internal usdg;
    MockLighter internal lighter;
    uint48 internal account;
    address internal stranger = makeAddr("gedho.stranger");

    function setUp() public virtual {
        vm.warp(1_796_000_400); // on the hour
        usdg = new MockToken("USDG", 6);
        lighter = new MockLighter(usdg);
        lighter.setPrice(PRICE);
        usdg.mint(address(this), 10_000e6);
        usdg.mint(address(lighter), 1_000_000e6);
        usdg.approve(address(lighter), type(uint256).max);
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 500e6);
        lighter.processAll();
        account = lighter.addressToAccountIndex(address(this));
    }

    function _lastResult() internal view returns (MockLighter.Result memory) {
        return lighter.result(lighter.executedPriorityRequestCount() - 1);
    }
}
