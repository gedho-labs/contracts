// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {BookMath} from "../../src/libraries/BookMath.sol";
import {Book} from "../../src/types/GedhoTypes.sol";

/// @notice The protocol fee of a series, charged to the Funding Box of one book.
contract BookFeeTest is Test {
    using BookMath for Book;

    uint256 internal constant SUPPLY = 10_000e18;
    uint256 internal constant FEE = 0.1e18;
    uint256 internal constant MAX_USDG = 1e12 * 1e6;

    Book private _book;

    /// @dev Capital of 10,000 USDG, and a box of 120 USDG: 20 in the vault, 100 at Lighter.
    function setUp() public {
        _book.collateral = 10_000e6;
        _book.boxCash = 20e6;
        _book.boxReceivable = 100e6;
    }

    /// @dev The index rose by 0.012 USD per share above the floor: 120 USD for 10,000 shares.
    function test_tenPercentOfTheRise() public {
        (uint256 fee, uint256 fromCash, uint256 drop) = _book.chargeFee(0.012e18, 0, FEE, SUPPLY);
        assertEq(fee, 12e6);
        assertEq(fromCash, 0, "Lighter pays first");
        assertEq(drop, 0.0012e18);
        assertEq(_book.boxCash, 20e6, "the vault keeps its cash for the Yield");
        assertEq(_book.boxReceivable, 88e6);
        assertEq(_book.collateral, 10_000e6, "the capital does not pay");
    }

    /// @dev What Lighter does not have comes from the vault.
    function test_restFromTheVault() public {
        (uint256 fee, uint256 fromCash,) = _book.chargeFee(0.11e18, 0, FEE, SUPPLY);
        assertEq(fee, 110e6);
        assertEq(fromCash, 10e6);
        assertEq(_book.boxCash, 10e6);
        assertEq(_book.boxReceivable, 0);
    }

    /// @dev Only the part above the floor counts.
    function test_aboveTheFloor() public {
        (uint256 fee,,) = _book.chargeFee(0.012e18, 0.005e18, FEE, SUPPLY);
        assertEq(fee, 7e6);
    }

    function test_nothingAtOrBelowTheFloor() public {
        _noFee(0.005e18, 0.005e18, FEE, SUPPLY);
        _noFee(-0.01e18, 0.005e18, FEE, SUPPLY);
    }

    function test_nothingWithoutAFeeOrShares() public {
        _noFee(0.012e18, 0, 0, SUPPLY);
        _noFee(0.012e18, 0, FEE, 0);
    }

    function test_nothingFromAnEmptyBox() public {
        _book.boxCash = 0;
        _book.boxReceivable = 0;
        _noFee(0.012e18, 0, FEE, SUPPLY);
    }

    /// @dev Only a guard: the box covers the rise of the index of a series.
    function test_atMostTheBox() public {
        (uint256 fee,, uint256 drop) = _book.chargeFee(0.012e18, 0, 0.2e18, 1_000_000e18);
        assertEq(fee, 120e6);
        assertEq(_book.boxCash + uint256(_book.boxReceivable), 0);
        assertEq(drop, 0.00012e18);
    }

    /// @dev A box that owes Lighter has the fee in the vault, and never owes more because of it.
    function test_boxThatOwesLighter() public {
        _book.boxCash = 150e6;
        _book.boxReceivable = -30e6;
        (uint256 fee, uint256 fromCash,) = _book.chargeFee(0.012e18, 0, FEE, SUPPLY);
        assertEq(fee, 12e6);
        assertEq(fromCash, 12e6);
        assertEq(_book.boxReceivable, -30e6);
    }

    function test_rounding() public {
        // 0.1 of 1e-6 USDG is less than a unit.
        _noFee(1e12 + 1, 1, FEE, 1e18);
        (uint256 fee,, uint256 drop) = _book.chargeFee(1e13, 0, FEE, 3e18);
        assertEq(fee, 3);
        assertEq(drop, 1e12, "exact");
        (fee,, drop) = _book.chargeFee(1e13, 0, FEE, 2_333_333_333_333_333_333);
        assertEq(fee, 2);
        assertEq(drop, 857_142_857_142 + 1, "up");
    }

    /// @dev The index falls by at least the fee per share, and the box by exactly the fee. So the box
    /// still covers the rise of the index after it, and the fee never makes the box owe Lighter.
    function testFuzz_fee(
        int256 index,
        int256 floor,
        uint256 rate,
        uint256 supply,
        uint256 cash,
        int256 receivable
    ) public {
        index = bound(index, -1e24, 1e24);
        floor = bound(floor, -1e24, 1e24);
        rate = bound(rate, 0, 0.2e18);
        supply = bound(supply, 1, 1e33);
        cash = bound(cash, 0, MAX_USDG);
        receivable = bound(receivable, -int256(cash), int256(MAX_USDG));
        (_book.boxCash, _book.boxReceivable) = (cash, receivable);
        int256 box = _book.box();

        (uint256 fee, uint256 fromCash, uint256 drop) = _book.chargeFee(index, floor, rate, supply);
        assertEq(_book.box(), box - int256(fee));
        assertGe(_book.box(), 0);
        assertEq(_book.boxCash, cash - fromCash);
        assertGe(_book.boxReceivable, receivable < 0 ? receivable : int256(0));
        assertEq(_book.collateral, 10_000e6);
        if (index <= floor) assertEq(fee, 0);
        // fee <= rate * (index - floor) * supply, and the drop is fee per share rounded up.
        if (fee != 0) {
            assertLe(fee * 1e48, uint256(index - floor) * rate * supply);
            assertGe(drop * supply, fee * 1e30);
            assertLt((drop - 1) * supply, fee * 1e30);
        } else {
            assertEq(drop, 0);
        }
    }

    function _noFee(int256 index, int256 floor, uint256 rate, uint256 supply) private {
        Book memory before = _book;
        (uint256 fee, uint256 fromCash, uint256 drop) = _book.chargeFee(index, floor, rate, supply);
        assertEq(fee + fromCash + drop, 0);
        assertEq(abi.encode(_book), abi.encode(before));
    }
}
