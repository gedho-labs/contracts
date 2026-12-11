// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Values of the books, 2 units with their short at 1,600 USD and equity of 1,600 USD.
contract VaultBooksTest is VaultSetup {
    uint256 internal constant SUPPLY = 4800e18;

    function setUp() public override {
        super.setUp();
        vault.setBook(_example());
        vault.mint(stranger, SUPPLY);
    }

    function _example() private view returns (Book memory b) {
        b.asset = 2 * unit;
        b.collateral = 1600e6;
        b.shortSize = 2 * unit;
        b.shortNotional = 3200e6;
    }

    function test_values() public view {
        assertEq(vault.equity(), 1600e6);
        assertEq(vault.nav(), 4800e6);
        assertEq(vault.sharePrice(), 1e18);
        assertEq(vault.marginRatio(), 0.5e18);
        assertEq(vault.referencePrice(), 1600e8);
        assertEq(vault.effectiveSupply(), SUPPLY);
        assertEq(abi.encode(vault.book()), abi.encode(_example()));
    }

    /// @dev Money that is sent to the vault belongs to no book.
    function test_giftsDoNotChangeTheValue() public {
        usdg.mint(address(vault), 1000e6);
        asset.mint(address(vault), unit);
        assertEq(vault.nav(), 4800e6);
    }

    /// @dev Shares that leave have their own book.
    function test_leavingSharesDoNotCount() public {
        Book memory entry;
        Book memory leaving;
        entry.asset = 1;
        leaving.asset = 2;
        vault.setRoundBooks(entry, leaving, 800e18);
        assertEq(vault.effectiveSupply(), 4000e18);
        assertEq(vault.totalSupply(), SUPPLY);
        assertEq(vault.sharePrice(), 1.2e18);
        (Book memory a, Book memory b) = vault.roundBooks();
        assertEq(abi.encode(a, b), abi.encode(entry, leaving));
    }

    function test_nothingLeftForTheShares() public {
        Book memory b = _example();
        b.adjustment = -10_000e6;
        vault.setBook(b);
        assertEq(vault.nav(), -5200e6);
        assertEq(vault.sharePrice(), 0);
    }

    function testFuzz_valuesEqualTheReference(uint256 amount, uint256 size, uint32 price) public {
        Book memory b = _example();
        b.asset = bound(amount, 0, 1e6 * unit);
        b.shortSize = bound(size, 1, 1e6 * unit);
        price = uint32(bound(price, 100, type(uint32).max));
        vault.setBook(b);
        _setPrice(price);
        uint256 p = uint256(price) * 1e6;
        uint256 scale = market.valueScale();
        assertEq(vault.nav(), ReferenceBook.nav(b, p, scale));
        assertEq(vault.equity(), ReferenceBook.equity(b, p, scale));
        assertEq(vault.marginRatio(), ReferenceBook.marginRatio(b, p, scale));
        assertEq(vault.referencePrice(), ReferenceBook.referencePrice(b, scale));
    }

    // ---------------------------------------------------------------- price

    function test_oldPriceIsStillShown() public {
        Book memory b = _example();
        b.asset = 3 * unit;
        vault.setBook(b);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.nav(), 6400e6);
    }

    /// @dev Without Chainlink the last price that the vault saw is shown.
    function test_lastPriceWithoutChainlink() public {
        Book memory b = _example();
        b.asset = 3 * unit;
        vault.setBook(b);
        vault.recordBook();

        feed.push(0);
        assertEq(vault.nav(), 6400e6, "no price");
        feed.push(-1);
        assertEq(vault.nav(), 6400e6, "negative price");
        feed.setBroken(true);
        assertEq(vault.nav(), 6400e6, "no answer");
        vault.recordBook();
        assertEq(vault.nav(), 6400e6, "nothing to record");

        feed.setBroken(false);
        feed.push(1700e8);
        assertEq(vault.nav(), 6500e6, "Chainlink is back");
    }

    function test_bookUpdated() public {
        vault.setFundingIndex(-7);
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(_example(), -7, SUPPLY, 0);
        vault.recordBook();
        vault.setGoodPrice(1600e8);
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(_example(), -7, SUPPLY, 1600e8);
        vault.recordBook();
    }
}
