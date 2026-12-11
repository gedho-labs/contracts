// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test} from "forge-std/Test.sol";

import {BookMath} from "../../src/libraries/BookMath.sol";
import {PositionMath} from "../../src/libraries/PositionMath.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";

/// @notice The sizes that bring a book back to 2x, against the reference and the worked numbers.
contract PositionMathTest is Test {
    uint256 internal constant SCALE = 1e20;
    uint256 internal constant LOT = 0.0001e18;
    uint256 internal constant TOLERANCE = 100;

    /// @dev Short of 4 ETH at 1,666.6667 USD: asset, short and equity are 6,667, 6,667 and 3,333.
    function _book() private pure returns (Book memory b, uint256 price) {
        price = 1666.66666667e8;
        b.asset = 4e18;
        b.collateral = 3333.333333e6;
        b.shortSize = 4e18;
        b.shortNotional = 6666.666667e6;
    }

    /// @dev ETH rises by 24%: short $8,267, equity $1,733. Closing $1,600 of the short and selling the
    /// same ETH leaves short and asset at $6,667 and the collateral at $3,333.
    function test_reductionBringsTheBookBackTo2x() public pure {
        (Book memory b, uint256 price) = _book();
        price = price * 124 / 100;
        uint256 size = PositionMath.reduction(b, price, SCALE, LOT);
        assertEq(size % LOT, 0);
        assertApproxEqAbs(uint256(BookMath.valueUp(size, price, SCALE)), 1600e6, 0.21e6);

        b.shortSize -= size;
        b.shortNotional -= BookMath.valueUp(size, price, SCALE);
        b.asset -= size;
        b.collateral += BookMath.valueDown(size, price, SCALE);
        assertApproxEqAbs(BookMath.equity(b, price, SCALE), 3333.333333e6, 0.3e6);
        assertApproxEqRel(BookMath.referencePrice(b, SCALE), price, 0.0001e18);
    }

    function test_reductionIsZeroAtTwoTimes() public pure {
        (Book memory b, uint256 price) = _book();
        assertLe(PositionMath.reduction(b, price, SCALE, LOT), 1e14);
        b.collateral += 100e6;
        assertEq(PositionMath.reduction(b, price, SCALE, LOT), 0);
    }

    function test_reductionIsNeverMoreThanTheShort() public pure {
        (Book memory b, uint256 price) = _book();
        b.adjustment = -10_000e6;
        assertEq(PositionMath.reduction(b, price, SCALE, LOT), 4e18);
    }

    function testFuzz_reductionEqualsTheReference(
        uint256 asset,
        uint256 size,
        int256 collateral,
        uint256 capital,
        uint256 price
    ) public pure {
        Book memory b;
        b.asset = bound(asset, 0, 1e6 * 1e18);
        b.shortSize = bound(size, 0, 1e6 * 1e18) / LOT * LOT;
        price = bound(price, 1e8, 1e6 * 1e8);
        b.shortNotional = BookMath.valueDown(b.shortSize, price, SCALE);
        b.collateral = bound(collateral, -1e12 * 1e6, 1e12 * 1e6);
        b.capitalCash = bound(capital, 0, 1e12 * 1e6);
        assertEq(
            PositionMath.reduction(b, price, SCALE, LOT),
            ReferenceBook.reduction(b, price, SCALE, LOT)
        );
    }

    function test_targetIsTwoThirdsOfTheValueRoundedDownToTheLot() public pure {
        // $10,000 at $1,600: 4.16666... ETH.
        assertEq(PositionMath.targetShort(10_000e6, 1600e8, SCALE, LOT), 4.1666e18);
        assertEq(PositionMath.targetShort(0, 1600e8, SCALE, LOT), 0);
        assertEq(PositionMath.targetShort(-5e6, 1600e8, SCALE, LOT), 0);
    }

    function test_reopenIsLimitedByWhatTheBookCanBuy() public pure {
        Book memory b;
        b.asset = 1e18;
        // Worth $1,600 of asset and $3,200 of capital, so the target is 2/3 of $4,800 = 2 ETH.
        b.capitalCash = 3200e6;
        assertEq(PositionMath.reopenSize(b, 4800e6, 1600e8, SCALE, LOT, TOLERANCE), 2e18);
        // $1,580 buys 0.9777 ETH at the worst price ($1,616), so 1.9777 ETH is all it can hold.
        b.capitalCash = 1580e6;
        assertEq(PositionMath.reopenSize(b, 4800e6, 1600e8, SCALE, LOT, TOLERANCE), 1.9777e18);
    }

    function test_purchaseCostIsRoundedUpAtTheWorstPrice() public pure {
        assertEq(PositionMath.purchaseCost(1e18, 1600e8, SCALE, TOLERANCE), 1616e6);
        assertEq(PositionMath.purchaseCost(1, 1600e8, SCALE, TOLERANCE), 1);
    }

    /// @dev The three books together are at 2x again, which one book alone cannot show.
    function test_guardSizeCountsAllThreeBooks() public pure {
        (Book memory v, uint256 price) = _book();
        Book memory e = _book2();
        Book memory none;
        price = price * 136 / 100;
        uint256 all = PositionMath.guardSize(v, e, none, price, SCALE, LOT);
        uint256 vaultAlone = PositionMath.reduction(v, price, SCALE, LOT);
        uint256 entryAlone = PositionMath.reduction(e, price, SCALE, LOT);
        assertApproxEqAbs(all, vaultAlone + entryAlone, 2 * LOT);
        assertGt(all, vaultAlone);
        // The book of one is the same as the book alone.
        assertEq(
            PositionMath.guardSize(v, none, none, price, SCALE, LOT),
            PositionMath.reduction(v, price, SCALE, LOT)
        );
    }

    function _book2() private pure returns (Book memory b) {
        b.asset = 1e18;
        b.collateral = 833.333333e6;
        b.shortSize = 1e18;
        b.shortNotional = 1666.666667e6;
    }

    function test_shareRoundsRoundBooksDownAndTheVaultTakesTheRest() public pure {
        // 10 lots of reduction over 60, 30 and 10 lots of short.
        (uint256 toVault, uint256 toEntry, uint256 toLeaving) =
            PositionMath.share(10 * LOT, 60 * LOT, 30 * LOT, 10 * LOT, LOT);
        assertEq(toEntry, 3 * LOT);
        assertEq(toLeaving, 1 * LOT);
        assertEq(toVault, 6 * LOT);
        // A part below one lot is not given to a round book.
        (toVault, toEntry, toLeaving) = PositionMath.share(LOT, 60 * LOT, 30 * LOT, 10 * LOT, LOT);
        assertEq(toVault, LOT);
        assertEq(toEntry + toLeaving, 0);
    }

    function test_shareGoesToTheOthersWhenTheVaultHasNoShortLeft() public pure {
        (uint256 toVault, uint256 toEntry, uint256 toLeaving) =
            PositionMath.share(5 * LOT, 0, 30 * LOT, 10 * LOT, LOT);
        assertEq(toVault, 0);
        assertEq(toEntry + toLeaving, 5 * LOT);
        assertLe(toLeaving, 10 * LOT);
    }

    function testFuzz_shareIsTheSizeCappedByTheShort(
        uint256 size,
        uint256 vault,
        uint256 entry,
        uint256 leaving
    ) public pure {
        (vault, entry, leaving) =
        (bound(vault, 0, 1e6) * LOT, bound(entry, 0, 1e6) * LOT, bound(leaving, 0, 1e6) * LOT);
        size = bound(size, 0, 3e6) * LOT;
        (uint256 toVault, uint256 toEntry, uint256 toLeaving) =
            PositionMath.share(size, vault, entry, leaving, LOT);
        assertEq(toVault + toEntry + toLeaving, Math.min(size, vault + entry + leaving));
        assertLe(toVault, vault);
        assertLe(toEntry, entry);
        assertLe(toLeaving, leaving);
    }
}
