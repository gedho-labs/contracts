// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";
import {ReferenceSeries} from "../reference/ReferenceSeries.sol";

/// @notice The reference books give the worked numbers of a vault with 10,000 USD.
contract ReferenceBookTest is Test {
    uint256 internal constant SCALE = 1e20;
    uint256 internal constant LOT = 0.0001e18;

    using ReferenceBook for Book;
    using ReferenceSeries for ReferenceSeries.Series;

    uint256 internal constant SUPPLY = 10_000e18;

    /// @dev Short of 4 ETH at 1,666.6667 USD, so that ETH, short and equity are 6,667, 6,667 and 3,333.
    function _book() private pure returns (Book memory b, uint256 price) {
        price = 1666.66666667e8;
        b.asset = 4e18;
        b.collateral = 3333.333333e6;
        b.openShort(4e18, 6666.666667e6);
    }

    function test_fundingExample() public pure {
        (Book memory b, uint256 price) = _book();
        assertEq(b.nav(price, SCALE), 10_000e6 - 1, "rounded down by one");
        assertEq(b.equity(price, SCALE), 3333.333333e6);

        int256 index = b.applyFunding(20e6, SUPPLY);
        assertEq(b.equity(price, SCALE), 3333.333333e6);
        assertEq(b.box(), 20e6);
        assertEq(b.nav(price, SCALE), 10_020e6 - 1);
        assertEq(index, 0.002e18);

        index += b.applyFunding(-30e6, SUPPLY);
        assertEq(b.equity(price, SCALE), 3323.333333e6);
        assertEq(b.box(), 0);
        assertEq(b.nav(price, SCALE), 9990e6 - 1);
        assertEq(index, -0.001e18);
        assertEq(b.adjustment, -10e6);
    }

    function test_priceDoesNotChangeTheValueWhenEthMatches() public pure {
        (Book memory b,) = _book();
        assertApproxEqAbs(b.nav(1000e8, SCALE), 10_000e6, 1);
        assertApproxEqAbs(b.nav(1621e8, SCALE), 10_000e6, 1);
        assertApproxEqAbs(b.nav(2400e8, SCALE), 10_000e6, 1);
    }

    function test_marginAndReferencePrice() public pure {
        (Book memory b, uint256 price) = _book();
        assertApproxEqAbs(b.marginRatio(price, SCALE), 0.5e18, 1e9);
        assertApproxEqAbs(b.referencePrice(SCALE), price, 10);
        assertLe(b.reduction(price, SCALE, LOT), 1e14, "at most the rounding");
        b.closeShort(4e18, 6666.666667e6);
        assertEq(b.referencePrice(SCALE), 0);
    }

    /// @dev ETH rises by 24%: short 8,267, equity 1,733, close 1,600.
    function test_reductionExample() public pure {
        (Book memory b, uint256 price) = _book();
        price = price * 124 / 100;
        assertApproxEqAbs(b.equity(price, SCALE), 1733.333333e6, 1);
        uint256 size = b.reduction(price, SCALE, LOT);
        assertEq(size % 1e14, 0);
        assertApproxEqAbs(ReferenceBook.valueUp(size, price, SCALE), 1600e6, 0.21e6);

        int256 value = ReferenceBook.valueUp(size, price, SCALE);
        b.closeShort(size, uint256(value));
        b.asset -= size;
        b.collateral += ReferenceBook.valueDown(size, price, SCALE);
        assertApproxEqAbs(b.equity(price, SCALE), 3333.333333e6, 0.3e6);
        assertApproxEqAbs(b.marginRatio(price, SCALE), 0.5e18, 0.0001e18);
        assertApproxEqRel(b.referencePrice(SCALE), price, 0.0001e18);
    }

    function test_reductionIsNeverMoreThanTheShort() public pure {
        (Book memory b, uint256 price) = _book();
        b.adjustment = -10_000e6;
        assertEq(b.reduction(price, SCALE, LOT), 4e18);
    }

    function test_settlementExample() public pure {
        ReferenceSeries.Series memory s = ReferenceSeries.open(1e18, 0.5e18);
        assertEq(s.sharesFor(10_000e18), 10_000e18);
        (uint256 pack, uint256 fix, uint256 yield) = s.values(1.004e18, 0.504e18);
        assertEq(pack, 1.004e18);
        assertEq(yield, 0.004e18);
        assertEq(fix, 1e18);
    }

    function testFuzz_fixAndYieldAreThePack(uint256 start, uint256 price, int256 change)
        public
        pure
    {
        start = bound(start, 0.1e18, 10e18);
        price = bound(price, 0, 10e18);
        change = bound(change, -1e18, 1e18);
        ReferenceSeries.Series memory s = ReferenceSeries.open(start, 0);
        (uint256 pack, uint256 fix, uint256 yield) = s.values(price, change);
        assertEq(fix + yield, pack);
        if (change <= 0) assertEq(yield, 0);
    }

    function testFuzz_roundingDown(int256 a, uint256 b) public pure {
        a = bound(a, -1e30, 1e30);
        b = bound(b, 1, 1e30);
        int256 q = ReferenceBook.floorDiv(a, b);
        assertLe(q * int256(b), a);
        assertGt((q + 1) * int256(b), a);
    }
}
