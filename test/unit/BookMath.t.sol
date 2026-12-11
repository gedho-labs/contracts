// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {BookMath} from "../../src/libraries/BookMath.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";

/// @notice The formulas of the contract and the reference, written apart, give the same numbers.
contract BookMathTest is Test {
    uint256 internal constant MAX_UNITS = 1e9;
    uint256 internal constant SCALE = 1e20;
    uint256 internal constant MAX_USDG = 1e12 * 1e6;

    function _bound(Book memory b, uint256 decimals) private pure returns (Book memory) {
        b.asset = bound(b.asset, 0, MAX_UNITS * 10 ** decimals);
        b.shortSize = bound(b.shortSize, 0, MAX_UNITS * 10 ** decimals);
        b.collateral = bound(b.collateral, -int256(MAX_USDG), int256(MAX_USDG));
        b.shortNotional = bound(b.shortNotional, -int256(MAX_USDG), int256(MAX_USDG));
        b.adjustment = bound(b.adjustment, -int256(MAX_USDG), 0);
        b.capitalCash = bound(b.capitalCash, 0, MAX_USDG);
        b.boxCash = bound(b.boxCash, 0, MAX_USDG);
        b.boxReceivable = bound(b.boxReceivable, -int256(b.boxCash), int256(MAX_USDG));
        return b;
    }

    function testFuzz_valuesEqualTheReference(Book memory b, uint256 price, uint256 decimals)
        public
        pure
    {
        decimals = bound(decimals, 8, 18);
        uint256 scale = 10 ** (decimals + 2);
        b = _bound(b, decimals);
        price = bound(price, 1, 1e6 * 1e8);
        assertEq(BookMath.box(b), ReferenceBook.box(b), "box");
        assertEq(BookMath.equity(b, price, scale), ReferenceBook.equity(b, price, scale), "equity");
        assertEq(BookMath.nav(b, price, scale), ReferenceBook.nav(b, price, scale), "nav");
        assertEq(
            BookMath.referencePrice(b, scale),
            ReferenceBook.referencePrice(b, scale),
            "reference price"
        );
        if (b.shortSize == 0) return;
        assertEq(
            BookMath.marginRatio(b, price, scale),
            ReferenceBook.marginRatio(b, price, scale),
            "margin ratio"
        );
    }

    function testFuzz_sharePriceEqualsTheReference(
        Book memory b,
        uint256 price,
        uint256 supply,
        uint256 decimals
    ) public pure {
        decimals = bound(decimals, 8, 18);
        uint256 scale = 10 ** (decimals + 2);
        b = _bound(b, decimals);
        price = bound(price, 1, 1e6 * 1e8);
        supply = bound(supply, 1, 1e30);
        if (ReferenceBook.nav(b, price, scale) <= 0) {
            assertEq(BookMath.sharePrice(b, price, supply, scale), 0);
        } else {
            assertEq(
                BookMath.sharePrice(b, price, supply, scale),
                ReferenceBook.sharePrice(b, price, supply, scale)
            );
        }
    }

    /// @dev The same position in two tokens that differ only in their decimals.
    function testFuzz_decimalsDoNotChangeTheValue(uint256 units, uint256 price) public pure {
        units = bound(units, 0, MAX_UNITS * 1e8);
        price = bound(price, 1, 1e6 * 1e8);
        assertEq(
            BookMath.valueDown(units, price, 1e10), BookMath.valueDown(units * 1e10, price, 1e20)
        );
        assertEq(BookMath.valueUp(units, price, 1e10), BookMath.valueUp(units * 1e10, price, 1e20));
    }

    function test_oneTokenOfEightDecimals() public pure {
        assertEq(BookMath.valueDown(1e8, 100_000e8, 1e10), 100_000e6);
        assertEq(BookMath.valueUp(1e8, 100_000e8, 1e10), 100_000e6);
    }

    function test_noShares() public pure {
        Book memory b;
        b.capitalCash = 1e6;
        assertEq(BookMath.sharePrice(b, 1600e8, 0, SCALE), 0);
    }

    function test_noShort() public pure {
        Book memory b;
        b.collateral = 1e6;
        assertEq(BookMath.marginRatio(b, 1600e8, SCALE), type(int256).max);
        assertEq(BookMath.referencePrice(b, SCALE), 0);
    }

    function test_referencePriceOfABookWithoutMoney() public pure {
        Book memory b;
        b.shortSize = 1e18;
        b.collateral = -1;
        assertEq(BookMath.referencePrice(b, SCALE), 0);
    }

    function test_rounding() public pure {
        assertEq(BookMath.valueDown(1, 1600e8, SCALE), 0);
        assertEq(BookMath.valueUp(1, 1600e8, SCALE), 1);
        assertEq(BookMath.mulDivFloor(7, 1, 2), 3);
        assertEq(BookMath.mulDivFloor(-7, 1, 2), -4);
        assertEq(BookMath.mulDivFloor(-8, 1, 2), -4);
        assertEq(BookMath.mulDivFloor(0, 1, 2), 0);
    }

    function testFuzz_mulDivFloor(int256 a, uint256 factor, uint256 divisor) public pure {
        a = bound(a, -1e30, 1e30);
        factor = bound(factor, 0, 1e30);
        divisor = bound(divisor, 1, 1e30);
        int256 q = BookMath.mulDivFloor(a, factor, divisor);
        int256 exact = a * int256(factor);
        assertLe(q * int256(divisor), exact);
        assertGt((q + 1) * int256(divisor), exact);
    }

    /// @dev A product above 256 bits does not overflow.
    function test_largeProducts() public pure {
        assertEq(BookMath.mulDivFloor(type(int256).min + 1, 1e30, 1e30), type(int256).min + 1);
    }
}
