// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {MockLighter} from "../../mocks/MockLighter.sol";
import {LighterSetup} from "./LighterSetup.sol";

contract MockLighterOrdersTest is LighterSetup {
    uint256 internal constant SHORT = 6000; // 0.6 ETH, 960 USDG

    function _open() private {
        (uint256 filled, uint256 notional) = lighter.trade(account, true, SHORT, PRICE);
        assertEq(filled, SHORT);
        assertEq(notional, 960e6);
    }

    function _order(uint48 size, uint32 limit, uint8 isAsk) private {
        lighter.createOrder(account, 0, size, limit, isAsk, 1);
        lighter.processAll();
    }

    function test_openingAShortKeepsTheValue() public {
        _open();
        assertEq(lighter.account(account).position, -int256(SHORT));
        assertEq(lighter.account(account).cash, 500e6 + 960e6);
        assertEq(lighter.value(account), 500e6);
    }

    function test_shortLosesWhenEthRises() public {
        _open();
        lighter.setPrice(170_000);
        assertEq(lighter.value(account), 440e6);
        lighter.setPrice(150_000);
        assertEq(lighter.value(account), 560e6);
    }

    function test_openingNeedsTheInitialMargin() public {
        (uint256 filled,) = lighter.trade(account, true, 6251, PRICE); // 1,000.16 USDG
        assertEq(filled, 0);
        (filled,) = lighter.trade(account, true, 6250, PRICE);
        assertEq(filled, 6250);
    }

    /// @dev Through zero to the other side is a new position, and needs its margin.
    function test_turningAroundNeedsTheInitialMargin() public {
        _open();
        lighter.setPrice(200_000);
        (uint256 filled,) = lighter.trade(account, false, 2 * SHORT, 200_000);
        assertEq(filled, 0);
        (filled,) = lighter.trade(account, false, SHORT, 200_000);
        assertEq(filled, SHORT, "closing needs none");
    }

    function test_lowerInitialMarginOpensMore() public {
        lighter.setInitialMargin(account, 1000);
        (uint256 filled,) = lighter.trade(account, true, 6251, PRICE);
        assertEq(filled, 6251);
    }

    /// @dev Short of 100 USDG with 50 of margin. ETH rises, then 10% is closed.
    function test_freeCollateralAfterAnExit() public {
        lighter.setPrice(100_000);
        uint48 index = lighter.createSubaccount(address(this));
        lighter.moveBetween(account, index, 50e6);
        lighter.trade(index, true, 1000, 100_000);
        uint32[3] memory prices = [uint32(100_000), 105_000, 120_000];
        int256[3] memory atHalf = [int256(5e6), -2.25e6, -24e6];
        int256[3] memory atTenth = [int256(41e6), 35.55e6, 19.2e6];
        uint256 state = vm.snapshotState();
        for (uint256 i; i < 3; ++i) {
            lighter.setPrice(prices[i]);
            lighter.trade(index, false, 100, prices[i]);
            assertEq(lighter.freeCollateral(index), atHalf[i]);
            lighter.setInitialMargin(index, 1000);
            assertEq(lighter.freeCollateral(index), atTenth[i]);
            vm.revertToState(state);
        }
    }

    function test_contractOrderOnlyQueues() public {
        _open();
        lighter.createOrder(account, 0, 1000, PRICE, 0, 1);
        assertEq(lighter.account(account).position, -int256(SHORT));
        lighter.processAll();
        assertEq(lighter.account(account).position, -5000);
    }

    function test_contractOrderFillsCompletely() public {
        _open();
        _order(1000, 168_000, 0);
        MockLighter.Result memory r = _lastResult();
        assertTrue(r.accepted);
        assertEq(r.size, 1000);
        assertEq(r.notional, 160e6);
    }

    function test_contractOrderFillsInPart() public {
        _open();
        lighter.setLiquidity(300);
        _order(1000, PRICE, 0);
        assertEq(_lastResult().size, 300);
        _order(1000, PRICE, 0);
        assertEq(_lastResult().size, 0, "nothing left to trade with");
        assertEq(lighter.account(account).position, -5700);
    }

    function test_contractOrderFailsWithoutLiquidity() public {
        _open();
        lighter.setLiquidity(0);
        _order(1000, PRICE, 0);
        assertTrue(_lastResult().processed);
        assertEq(_lastResult().size, 0);
    }

    function test_contractOrderFailsAboveItsPrice() public {
        _open();
        lighter.setBookPrice(168_001);
        _order(1000, 168_000, 0);
        assertEq(_lastResult().size, 0);
        lighter.setBookPrice(168_000);
        _order(1000, 168_000, 0);
        assertEq(_lastResult().size, 1000);
    }

    /// @dev A jump over the liquidation point. Only Lighter itself can close now.
    function test_orderCannotTakeAnAccountBelowZero() public {
        _open();
        lighter.setPrice(400_000);
        _order(0, type(uint32).max / 100, 0);
        assertEq(_lastResult().size, 0);
        (uint256 filled,) = lighter.trade(account, false, SHORT, 500_000);
        assertEq(filled, 0);
        assertEq(lighter.account(account).position, -int256(SHORT));
    }

    /// @dev Without a cancellation first, it still fills after the order of the contract.
    function test_waitingOrderFillsLater() public {
        _open();
        lighter.placeOrder(account, true, 1000, 170_000);
        _order(0, PRICE, 0);
        assertEq(lighter.account(account).position, 0);
        lighter.setInitialMargin(account, 1000);
        (uint256 filled, uint256 notional) = lighter.takeOrder(account);
        assertEq(filled, 1000);
        assertEq(notional, 170e6);
        assertEq(lighter.account(account).position, -1000, "short again");
        assertEq(lighter.bookPrice(), PRICE);
    }

    function test_waitingOrdersFillInOrderAndInPart() public {
        lighter.placeOrder(account, true, 1000, 170_000);
        lighter.placeOrder(account, true, 500, 180_000);
        lighter.setLiquidity(400);
        (uint256 filled, uint256 notional) = lighter.takeOrder(account);
        assertEq(filled, 400);
        assertEq(notional, 400 * 170_000);
        assertEq(lighter.restingOrders(account), 2);
        lighter.setLiquidity(type(uint256).max);
        (filled, notional) = lighter.takeOrder(account);
        assertEq(filled, 600);
        assertEq(notional, 600 * 170_000);
        (, notional) = lighter.takeOrder(account);
        assertEq(notional, 500 * 180_000);
        assertEq(lighter.restingOrders(account), 0);
    }

    function test_cancellingRemovesWaitingOrders() public {
        _open();
        lighter.placeOrder(account, true, 1000, 170_000);
        lighter.placeOrder(account, false, 1000, 150_000);
        lighter.cancelAllOrders(account);
        assertEq(lighter.restingOrders(account), 2, "only queued");
        lighter.processAll();
        assertEq(lighter.restingOrders(account), 0);
    }

    function test_onlyWaitingOrdersHaveAMinimum() public {
        vm.expectRevert("minimum");
        lighter.placeOrder(account, true, 49, PRICE);
        vm.expectRevert("minimum");
        lighter.placeOrder(account, true, 60, 160_000);
        (uint256 filled,) = lighter.trade(account, true, 1, PRICE);
        assertEq(filled, 1);
    }

    function test_sizeZeroClosesEverything() public {
        _open();
        _order(0, PRICE, 0);
        assertEq(lighter.account(account).position, 0);
        assertEq(_lastResult().size, SHORT);
    }

    function test_sizeZeroWithoutAPositionDoesNothing() public {
        _order(0, PRICE, 0);
        assertFalse(_lastResult().accepted);
    }

    function test_contractOrderCannotGrowTheShort() public {
        _open();
        _order(1000, 1, 1);
        assertFalse(_lastResult().accepted);
        assertEq(lighter.account(account).position, -int256(SHORT));
    }

    function test_contractOrderCannotTurnTheShortAround() public {
        _open();
        _order(uint48(SHORT + 1), PRICE, 0);
        assertEq(_lastResult().size, SHORT);
        assertEq(lighter.account(account).position, 0);
    }

    /// @dev A price limit that is too high makes the order too large for the market.
    function test_orderAboveTheQuoteLimit() public {
        _open();
        uint256 most = uint256(type(uint48).max) / type(uint32).max;
        assertGt(most, SHORT);
        usdg.mint(address(this), 100_000_000e6);
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 100_000_000e6);
        lighter.processAll();
        lighter.trade(account, true, 100_000, PRICE);
        _order(70_000, type(uint32).max, 0);
        assertFalse(_lastResult().accepted, "given size is refused");
        _order(0, type(uint32).max, 0);
        assertEq(_lastResult().size, most, "whole position is cut");
    }

    function test_badOrdersAreRefusedOnChain() public {
        bytes4 bad = MockLighter.AdditionalZkLighter_Error.selector;
        vm.expectRevert(bad);
        lighter.createOrder(account, 0, 1, 0, 0, 1);
        vm.expectRevert(bad);
        lighter.createOrder(account, 0, 1, 1, 2, 1);
        vm.expectRevert(bad);
        lighter.createOrder(account, 0, 1, 1, 0, 2);
    }

    function test_orderInAnotherMarketDoesNothing() public {
        _open();
        lighter.createOrder(account, 1, 0, PRICE, 0, 1);
        lighter.processAll();
        assertFalse(_lastResult().accepted);
    }

    /// @dev A trade only moves money between cash and position.
    function testFuzz_valueChangesOnlyByTheSpread(uint32 mark, uint32 book, uint256 size) public {
        mark = uint32(bound(mark, 50_000, 160_000));
        book = uint32(bound(book, mark, mark + 10_000));
        size = bound(size, 1, 1000);
        lighter.setPrice(mark);
        lighter.setBookPrice(book);
        int256 before = lighter.value(account);
        lighter.trade(account, true, size, 1);
        assertEq(lighter.value(account) - before, int256(size * (book - mark)));
        lighter.trade(account, false, size, type(uint32).max);
        assertEq(lighter.value(account), before);
    }
}
