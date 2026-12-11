// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IZkLighter} from "../../../src/interfaces/IZkLighter.sol";
import {LighterSetup} from "./LighterSetup.sol";

/// @notice Two markets of one Lighter do not touch each other.
contract MockLighterMarketsTest is LighterSetup {
    uint16 internal constant OTHER = 7;
    uint48 internal second;

    function setUp() public override {
        super.setUp();
        lighter.addMarket(OTHER, 500);
        lighter.setPrice(OTHER, 1000);
        usdg.mint(stranger, 10_000e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), type(uint256).max);
        lighter.deposit(stranger, USDG_ASSET, ROUTE, 500e6);
        vm.stopPrank();
        lighter.processAll();
        second = lighter.addressToAccountIndex(stranger);
        lighter.useMarket(second, OTHER);
        // 0.5 ETH short, and 80 USD of the other.
        lighter.trade(account, true, 5000, PRICE);
        lighter.trade(second, true, 80_000, 1000);
    }

    function test_priceMovesOneMarket() public {
        assertEq(lighter.value(account), 500e6);
        assertEq(lighter.value(second), 500e6);
        lighter.setPrice(PRICE + 100);
        assertEq(lighter.value(account), 500e6 - 0.5e6);
        assertEq(lighter.value(second), 500e6);
        lighter.setPrice(OTHER, 1100);
        assertEq(lighter.value(account), 500e6 - 0.5e6);
        assertEq(lighter.value(second), 500e6 - 8e6);
    }

    function test_fundingOfOneMarket() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        lighter.settleFunding(1e8);
        assertEq(lighter.value(account), 500.5e6);
        assertEq(lighter.value(second), 500e6);
        lighter.settleFunding(OTHER, 1e8);
        assertEq(lighter.value(account), 500.5e6);
        assertEq(lighter.value(second), 508e6);
        vm.expectRevert(bytes("funding settled"));
        lighter.settleFunding(OTHER, 1e8);
    }

    function test_liquidityAndBookOfOneMarket() public {
        lighter.setLiquidity(OTHER, 10);
        lighter.setBookPrice(OTHER, 990);
        (uint256 filled, uint256 notional) = lighter.trade(second, false, 100, 1000);
        assertEq(filled, 10);
        assertEq(notional, 10 * 990);
        (filled, notional) = lighter.trade(account, false, 100, PRICE);
        assertEq(filled, 100);
        assertEq(notional, 100 * uint256(PRICE));
    }

    function test_marginOfOneMarket() public {
        vm.expectRevert(bytes("margin"));
        lighter.setInitialMargin(second, 499);
        lighter.setInitialMargin(second, 500);
        lighter.setInitialMargin(account, 120);
    }

    function test_ordersOfAnotherMarketAreIgnored() public {
        lighter.createOrder(account, OTHER, 100, type(uint32).max, 0, 1);
        lighter.processAll();
        assertFalse(_lastResult().accepted);
        vm.prank(stranger);
        lighter.createOrder(second, 0, 100, type(uint32).max, 0, 1);
        lighter.processAll();
        assertFalse(_lastResult().accepted);
        vm.prank(stranger);
        IZkLighter(address(lighter)).createOrder(second, OTHER, 100, type(uint32).max, 0, 1);
        lighter.processAll();
        assertTrue(_lastResult().accepted);
        assertEq(_lastResult().size, 100);
    }

    function test_positionStaysInItsMarket() public {
        vm.expectRevert(bytes("position"));
        lighter.useMarket(second, 0);
    }
}
