// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {LighterSetup} from "./LighterSetup.sol";

contract MockLighterFundingTest is LighterSetup {
    uint256 internal hour;

    function setUp() public override {
        super.setUp();
        hour = vm.getBlockTimestamp();
    }

    function test_positiveFundingIsPaidToTheShort() public {
        lighter.trade(account, true, 6000, PRICE);
        lighter.settleFunding(0.01e8); // 0.01 USDG for 1 ETH
        assertEq(lighter.fundingAt(account, hour), 0.006e6);
        assertEq(lighter.value(account), 500.006e6);
    }

    function test_negativeFundingIsPaidByTheShort() public {
        lighter.trade(account, true, 6000, PRICE);
        lighter.settleFunding(-0.01e8);
        assertEq(lighter.fundingAt(account, hour), -0.006e6);
        assertEq(lighter.value(account), 499.994e6);
    }

    /// @dev A payment seen on Lighter: long 9.3010 ETH, 0.01470960 USDG for 1 ETH, change -0.136813.
    function test_amountOfARealPayment() public {
        lighter.setInitialMargin(account, 120);
        lighter.trade(account, false, 93_010, PRICE);
        lighter.settleFunding(1_470_960);
        assertEq(lighter.fundingAt(account, hour), -136_813);
    }

    function test_noPositionNoFunding() public {
        lighter.settleFunding(1e8);
        assertEq(lighter.value(account), 500e6);
    }

    function test_onceAnHour() public {
        lighter.settleFunding(1);
        vm.warp(hour + 59 minutes);
        vm.expectRevert("funding settled");
        lighter.settleFunding(1);
        vm.warp(hour + 1 hours);
        lighter.settleFunding(1);
    }

    function test_hoursAreKept() public {
        lighter.trade(account, true, 1e4, 1);
        assertEq(lighter.account(account).position, 0, "too little margin");
        lighter.trade(account, true, 5000, 1);
        lighter.settleFunding(2e6);
        vm.warp(hour + 1 hours);
        lighter.settleFunding(-4e6);
        assertEq(lighter.fundingAt(account, hour), 0.01e6);
        assertEq(lighter.fundingAt(account, hour + 1 hours), -0.02e6);
    }
}
