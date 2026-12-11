// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {BookMath} from "../../src/libraries/BookMath.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";

contract BookChangesTest is Test {
    uint256 internal constant SCALE = 1e20;
    using BookMath for Book;

    uint256 internal constant SUPPLY = 10_000e18;
    uint256 internal constant PRICE = 1666.66666667e8;

    Book private _book;

    /// @dev ETH and short of 6,667 USD, equity of 3,333.
    function setUp() public {
        _book.asset = 4e18;
        _book.collateral = 3333.333333e6;
        _book.openShort(4e18, 6666.666667e6);
    }

    function test_openAndCloseShort() public {
        _book.openShort(1e18, 1700e6);
        assertEq(_book.shortSize, 5e18);
        assertEq(_book.shortNotional, 8366.666667e6);
        _book.closeShort(5e18, 9000e6);
        assertEq(_book.shortSize, 0);
        assertEq(_book.shortNotional, -633.333333e6, "closed at a loss");
    }

    /// @dev The profit or loss of a closed short stays in the equity.
    function testFuzz_closingAtThePriceDoesNotChangeTheEquity(uint256 price, uint256 size) public {
        price = bound(price, 1e8, 100_000e8);
        size = bound(size, 0, 4e18);
        int256 before = _book.equity(price, SCALE);
        _book.closeShort(size, uint256(BookMath.valueUp(size, price, SCALE)));
        assertApproxEqAbs(_book.equity(price, SCALE), before, 1);
    }

    function test_closingMoreThanTheShortFails() public {
        vm.expectRevert();
        this.close(4e18 + 1);
    }

    function close(uint256 size) external {
        _book.closeShort(size, 1);
    }

    function test_positiveFundingGoesToTheBox() public {
        int256 equity = _book.equity(PRICE, SCALE);
        _book.addFunding(20e6);
        assertEq(_book.boxReceivable, 20e6);
        assertEq(_book.boxCash, 0);
        assertEq(_book.equity(PRICE, SCALE), equity);
    }

    /// @dev The box pays first. Its money in the vault stays there, and the box owes Lighter.
    function test_negativeFundingWithTheBoxInTheVault() public {
        _book.boxCash = 20e6;
        _book.addFunding(-5e6);
        assertEq(_book.boxCash, 20e6);
        assertEq(_book.boxReceivable, -5e6);
        assertEq(_book.box(), 15e6);
        assertEq(_book.adjustment, 0);
    }

    function test_negativeFundingAboveTheBox() public {
        _book.boxCash = 20e6;
        _book.addFunding(-30e6);
        assertEq(_book.box(), 0);
        assertEq(_book.boxReceivable, -20e6);
        assertEq(_book.adjustment, -10e6);
    }

    function testFuzz_fundingEqualsTheReference(uint256 cash, int256 receivable, int256 funding)
        public
    {
        _book.boxCash = bound(cash, 0, 1e12);
        _book.boxReceivable = bound(receivable, -int256(_book.boxCash), 1e12);
        funding = bound(funding, -1e13, 1e13);
        Book memory expected = _book;
        ReferenceBook.applyFunding(expected, funding, SUPPLY);
        int256 nav = _book.nav(PRICE, SCALE);
        _book.addFunding(funding);
        assertEq(abi.encode(_book), abi.encode(expected));
        assertEq(_book.nav(PRICE, SCALE), nav + funding, "all of it is in the value");
        assertGe(_book.box(), 0);
    }

    function test_boxPaysTheCost() public {
        _checkCost(0, 0);
        _checkCost(2e6, 2e6);
        _checkCost(20e6, 4.8e6);
    }

    function _checkCost(uint256 box, uint256 paid) private {
        _book.boxCash = box;
        _book.boxReceivable = 0;
        int256 collateral = _book.collateral;
        int256 nav = _book.nav(PRICE, SCALE);
        assertEq(_book.payCost(4.8e6), paid);
        assertEq(_book.box(), int256(box - paid));
        assertEq(_book.collateral, collateral + int256(paid));
        assertEq(_book.adjustment, 0, "the trade has already cost its price");
        assertEq(_book.nav(PRICE, SCALE), nav);
    }
}
