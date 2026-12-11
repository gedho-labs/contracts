// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MockLighter} from "../../mocks/MockLighter.sol";
import {LighterSetup} from "./LighterSetup.sol";

contract MockLighterLiquidationTest is LighterSetup {
    uint256 internal constant SHORT = 6250; // 1,000 USDG at 2x

    function setUp() public override {
        super.setUp();
        lighter.trade(account, true, SHORT, PRICE);
    }

    /// @dev From 2x the maintenance margin of 1.2% is reached after a rise of 48.2%.
    function test_liquidationPoint() public {
        lighter.setPrice(237_100);
        assertFalse(lighter.liquidatable(account));
        vm.expectRevert("enough margin");
        lighter.liquidate(account, SHORT, 237_100);
        lighter.setPrice(237_200);
        assertTrue(lighter.liquidatable(account));
    }

    function test_wholeShortIsLost() public {
        lighter.setPrice(238_000);
        int256 before = lighter.value(account);
        lighter.liquidate(account, SHORT, 239_000);
        MockLighter.Account memory a = lighter.account(account);
        assertEq(a.position, 0);
        assertEq(a.liquidatedSize, SHORT);
        assertEq(a.liquidatedNotional, SHORT * 239_000);
        assertEq(before - lighter.value(account), int256(SHORT * 1000));
        assertFalse(lighter.liquidatable(account));
    }

    function test_partOfTheShortIsLost() public {
        lighter.setPrice(238_000);
        lighter.liquidate(account, 2000, 238_000);
        assertEq(lighter.account(account).position, -int256(SHORT - 2000));
        assertEq(lighter.account(account).liquidatedSize, 2000);
    }

    /// @dev A jump over the liquidation point costs the account everything, but not more.
    function test_accountIsNeverWorthLessThanNothing() public {
        lighter.setPrice(400_000);
        assertLt(lighter.value(account), 0);
        lighter.liquidate(account, SHORT, 400_000);
        assertEq(lighter.value(account), 0);
        assertEq(lighter.account(account).liquidatedNotional, 1500e6);
    }

    function test_deleveragingNeedsNoMissingMargin() public {
        assertFalse(lighter.liquidatable(account));
        lighter.deleverage(account, 1000, PRICE);
        assertEq(lighter.account(account).position, -int256(SHORT - 1000));
        assertEq(lighter.account(account).liquidatedSize, 1000);
        assertEq(lighter.value(account), 500e6);
    }

    function test_nothingToLiquidate() public {
        vm.expectRevert("no such short");
        lighter.deleverage(account, SHORT + 1, PRICE);
    }

    /// @dev A part costs its part of the account, above and below zero.
    function test_partIsNeverFreeAndNeverTakesAll() public {
        lighter.setPrice(400_000);
        int256 cash = lighter.account(account).cash;
        lighter.liquidate(account, SHORT / 5, 400_000);
        assertEq(lighter.account(account).liquidatedNotional, uint256(cash) / 5);
        lighter.liquidate(account, SHORT - SHORT / 5, 400_000);
        assertEq(lighter.value(account), 0);
    }
}
