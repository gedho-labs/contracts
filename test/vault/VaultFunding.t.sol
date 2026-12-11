// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Vm} from "forge-std/Vm.sol";

import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Funding and costs of a vault with 10,000 USD.
contract VaultFundingTest is VaultSetup {
    uint256 internal constant SUPPLY = 10_000e18;
    uint64 internal constant HOUR = 1_796_000_400;

    /// @dev Asset and short of 6,667 USD, equity of 3,333.
    function setUp() public override {
        super.setUp();
        feed.push(1666.66666667e8);
        Book memory b;
        b.asset = 4 * unit;
        b.collateral = 3333.333333e6;
        b.shortSize = 4 * unit;
        b.shortNotional = 6666.666667e6;
        vault.setBook(b);
        vault.mint(stranger, SUPPLY);
    }

    function _box() private view returns (int256) {
        Book memory b = vault.book();
        return int256(b.boxCash) + b.boxReceivable;
    }

    // ---------------------------------------------------------------- funding

    /// @dev In whole dollars: asset 6,667, equity 3,333, 3,333, 3,323, box 0, 20, 0, value
    /// 10,000, 10,020, 9,990, index 0, 0.0020, -0.0010.
    function test_example() public {
        _checkExample(3333e6, 0, 10_000e6, 0);
        vault.applyFunding(HOUR, 20e6);
        _checkExample(3333e6, 20e6, 10_020e6, 0.002e18);
        vault.applyFunding(HOUR + 1 hours, -30e6);
        _checkExample(3323e6, 0, 9990e6, -0.001e18);
    }

    function _checkExample(int256 equity, int256 box, int256 nav, int256 index) private view {
        assertEq(vault.book().asset, 4 * unit);
        assertApproxEqAbs(vault.equity(), equity, 0.5e6);
        assertEq(_box(), box);
        assertApproxEqAbs(vault.nav(), nav, 1, "one for rounding");
        assertEq(vault.fundingIndex(), index);
    }

    /// @dev The index falls by all of it, also by what the box cannot pay.
    function test_negativeFundingAboveTheBox() public {
        vault.applyFunding(HOUR, 20e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.FundingApplied(HOUR + 1 hours, -30e6, -30e6, -0.001e18);
        vault.applyFunding(HOUR + 1 hours, -30e6);
        assertEq(vault.book().adjustment, -10e6);
    }

    function test_indexRoundsDown() public {
        vault.mint(stranger, 1);
        vault.applyFunding(HOUR, 1);
        assertEq(vault.fundingIndex(), 1e8 - 1);
        vault.applyFunding(HOUR + 1 hours, -1);
        assertEq(vault.fundingIndex(), -1);
    }

    function testFuzz_fundingEqualsTheReference(uint256 cash, int256 receivable, int256 funding)
        public
    {
        Book memory b = vault.book();
        b.boxCash = bound(cash, 0, 1e12);
        b.boxReceivable = bound(receivable, -int256(b.boxCash), 1e12);
        funding = bound(funding, -1e13, 1e13);
        vault.setBook(b);
        int256 index = ReferenceBook.applyFunding(b, funding, SUPPLY);
        vault.applyFunding(HOUR, funding);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.fundingIndex(), index);
    }

    function test_fundingRecordsTheBook() public {
        Book memory b = vault.book();
        b.boxReceivable = 20e6;
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, 0.002e18, SUPPLY, 0);
        vault.applyFunding(HOUR, 20e6);
    }

    /// @dev The price of every record is kept, not only the first.
    function test_fundingRemembersThePrice() public {
        Book memory b = vault.book();
        b.asset = 5 * unit;
        vault.setBook(b);
        vault.applyFunding(HOUR, 0);
        _setPrice(170_000);
        vault.applyFunding(HOUR + 1 hours, 0);
        feed.setBroken(true);
        assertEq(vault.nav(), 10_000e6 + 1700e6);
    }

    // ---------------------------------------------------------------- funding in a round

    function test_noRoundEventWithoutARound() public {
        vm.recordLogs();
        vault.applyFunding(HOUR, 20e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], IVaultEvents.RoundBooksUpdated.selector);
        }
    }

    function _openRound(uint256 entryShort, uint256 leavingShort, uint256 leavingShares) private {
        Book memory entry;
        Book memory leaving;
        entry.shortSize = entryShort;
        leaving.shortSize = leavingShort;
        vault.setRoundBooks(entry, leaving, leavingShares);
    }

    /// @dev Shorts of 4, 1 and 3 units.
    function test_fundingIsSharedByShort() public {
        _openRound(unit, 3 * unit, 2000e18);
        vault.applyFunding(HOUR, 16e6);
        (Book memory entry, Book memory leaving) = vault.roundBooks();
        assertEq(entry.collateral, 2e6);
        assertEq(leaving.collateral, 6e6);
        assertEq(_box(), 8e6);
        assertEq(vault.fundingIndex(), 0.001e18, "8 USD for 8,000 shares");
    }

    /// @dev The round gets less, the rest is for the vault.
    function test_sharedFundingIsRounded() public {
        _openRound(unit, 3 * unit, 0);
        vault.applyFunding(HOUR, 7);
        (Book memory entry, Book memory leaving) = vault.roundBooks();
        assertEq(entry.collateral, 0);
        assertEq(leaving.collateral, 2);
        assertEq(_box(), 5);

        vault.applyFunding(HOUR + 1 hours, -7);
        (entry, leaving) = vault.roundBooks();
        assertEq(entry.collateral, -1);
        assertEq(leaving.collateral, 2 - 3);
        assertEq(_box(), 5 - 3);
    }

    function testFuzz_sharedFundingIsNeitherLostNorMade(
        uint256 entryShort,
        uint256 leavingShort,
        int256 funding
    ) public {
        entryShort = bound(entryShort, 0, 1e6) * market.shortLot();
        leavingShort = bound(leavingShort, 0, 1e6) * market.shortLot();
        funding = bound(funding, -1e12, 1e12);
        _openRound(entryShort, leavingShort, 0);
        vault.applyFunding(HOUR, funding);
        (Book memory entry, Book memory leaving) = vault.roundBooks();
        assertEq(entry.collateral + leaving.collateral + _box() + vault.book().adjustment, funding);
        assertGe(_box(), 0);
    }

    function test_eventsOfARound() public {
        _openRound(unit, 0, 0);
        Book memory entry;
        Book memory leaving;
        entry.shortSize = unit;
        entry.collateral = 2e6;
        vm.expectEmit(address(vault));
        emit IVaultEvents.RoundBooksUpdated(entry, leaving);
        vm.expectEmit(address(vault));
        emit IVaultEvents.FundingApplied(HOUR, 10e6, 8e6, 0.0008e18);
        vault.applyFunding(HOUR, 10e6);
    }

    // ---------------------------------------------------------------- costs

    /// @dev The loss is already in the value. The box pays the capital, as far as it can.
    function test_costIsPaidByTheBox() public {
        vault.applyFunding(HOUR, 20e6);
        int256 nav = vault.nav();
        int256 equity = vault.equity();
        vm.expectEmit(address(vault));
        emit IVaultEvents.CostCharged(3, 4.8e6, 4.8e6);
        vault.chargeCost(3, 4.8e6);
        assertEq(vault.nav(), nav);
        assertEq(vault.equity(), equity + 4.8e6);
        assertEq(_box(), 15.2e6);
        assertEq(vault.fundingIndex(), 0.002e18 - 0.00048e18);
    }

    function test_costAboveTheBox() public {
        vault.applyFunding(HOUR, 2e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.CostCharged(1, 4.8e6, 2e6);
        vault.chargeCost(1, 4.8e6);
        assertEq(_box(), 0);
        assertEq(vault.book().adjustment, 0);
        assertEq(vault.fundingIndex(), 0.0002e18 - 0.00048e18);
    }

    /// @dev Shares that leave do not share the cost.
    function test_costDuringARound() public {
        _openRound(0, 1e18, 2000e18);
        Book memory b = vault.book();
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, -0.001e18, 8000e18, 0);
        vault.chargeCost(1, 8e6);
        assertEq(vault.fundingIndex(), -0.001e18);
    }

    function test_gainIsNotCharged() public {
        Book memory b = vault.book();
        vault.chargeCost(1, -4.8e6);
        vault.chargeCost(1, 0);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.fundingIndex(), 0);
    }

    function test_costRoundsUp() public {
        vault.mint(stranger, 1);
        vault.chargeCost(1, 1);
        assertEq(vault.fundingIndex(), -1e8);
    }
}
