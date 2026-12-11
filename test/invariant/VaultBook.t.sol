// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {Book, WithdrawalTicket} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "../vault/VaultSetup.sol";
import {VaultHandler} from "./VaultHandler.sol";

/// @notice What is always true for the books of a vault.
abstract contract VaultBookInvariants is VaultSetup {
    uint256 internal constant CAPITAL = 10_000e6;
    uint256 internal constant LOTS = 40_000;

    VaultHandler internal handler;

    /// @dev 4 units and their short at 1,600 USD, 200 USD of capital in the vault. After the first deposit.
    function _openPosition() internal {
        uint48 account = vault.lighterAccount();
        lighter.setInitialMargin(account, 1000);

        uint256 amount = LOTS * market.shortLot();
        uint256 paid = LOTS * START_PRICE;
        usdg.mint(address(vault), CAPITAL - paid);
        asset.mint(address(vault), amount);
        Book memory b;
        b.collateral = int256(uint256(terms.seedCollateral));
        b.capitalCash = terms.seedDeposit - terms.seedCollateral + CAPITAL - paid;
        b.asset = amount;
        vault.setBook(b);
        vault.setReservedCapital(200e6);
        vault.depositCollateral();
        lighter.processAll();
        (uint256 filled, uint256 notional) = lighter.trade(account, true, LOTS, START_PRICE);
        assertEq(filled, LOTS);
        vault.openShort(amount, notional);
    }

    /// @dev The box holds at least what any series, opened at any moment since the last settlement, can claim.
    function invariant_boxCoversTheIndex() public view {
        Book memory b = vault.book();
        int256 box = int256(b.boxCash) + b.boxReceivable;
        int256 claim = vault.fundingIndex() - handler.lowestIndex();
        assertGe(box * int256(P.SHARE_PRICE_SCALE), claim * int256(vault.effectiveSupply()));
    }

    function invariant_boxIsNeverNegative() public view {
        Book memory b = vault.book();
        assertGe(int256(b.boxCash) + b.boxReceivable, 0);
        assertLe(b.adjustment, 0);
    }

    /// @dev Asset and short are equal here, so no price changes the value by more than the rounding.
    function invariant_priceDoesNotChangeTheValue() public {
        Book memory b = vault.book();
        assertEq(b.asset, b.shortSize);
        feed.setBroken(false);
        int256 nav = vault.nav();
        uint256 share = vault.sharePrice();
        uint256 step = P.SHARE_PRICE_SCALE / vault.effectiveSupply() + 1;
        uint48[4] memory prices = [1, 1000e8, 1621e8, 1_000_000e8];
        for (uint256 i; i < prices.length; ++i) {
            feed.push(int256(uint256(prices[i])));
            assertApproxEqAbs(vault.nav(), nav, 1);
            assertApproxEqAbs(vault.sharePrice(), share, step);
        }
    }

    /// @dev The cash at Lighter is what the books say, with the money on its way and the protocol fee.
    function invariant_booksEqualTheMoney() public view {
        Book memory b = vault.book();
        (Book memory entry, Book memory leaving) = vault.roundBooks();
        (, uint256 feeAtLighter,) = vault.fees();
        int256 expected = _atLighter(b) + _atLighter(entry) + _atLighter(leaving)
            + int256(_openPayment() + feeAtLighter) - int256(vault.totalSent())
            + int256(lighter.depositsCredited(address(vault))) + int256(vault.totalReceived())
            - int256(lighter.withdrawalsExecuted(address(vault)));
        assertEq(lighter.account(vault.lighterAccount()).cash, expected);
    }

    function _atLighter(Book memory b) private pure returns (int256) {
        return b.collateral + b.shortNotional + b.adjustment + b.boxReceivable;
    }

    function invariant_vaultHoldsItsCash() public view {
        Book memory b = vault.book();
        (Book memory x, Book memory y) = vault.roundBooks();
        (uint256 fee,,) = vault.fees();
        uint256 cash = b.capitalCash + x.capitalCash + y.capitalCash + fee;
        assertGe(usdg.balanceOf(address(vault)), cash + b.boxCash + x.boxCash + y.boxCash);
        assertGe(asset.balanceOf(address(vault)), b.asset + x.asset + y.asset);
    }

    function invariant_seedIsLocked() public view {
        assertEq(vault.balanceOf(P.DEAD), 20e18);
    }

    /// @dev Yield that the series waits for. It left the box and is not in the vault.
    function _openPayment() internal view returns (uint256) {
        WithdrawalTicket memory t = vault.ticket(vault.seriesTicket());
        return t.amount - t.received;
    }
}

contract VaultBookInvariantTest is VaultBookInvariants {
    function setUp() public override {
        super.setUp();
        _seed();
        _openPosition();
        vault.mint(stranger, CAPITAL * 1e12);
        _openRound(vault.lighterAccount());
        vault.recordBook();

        handler = new VaultHandler(vault, lighter, feed, usdg, asset, START_PRICE);
        targetContract(address(handler));
    }

    function _openRound(uint48 account) internal virtual {}

    /// @dev The actions of the random order take effect.
    function test_actionsTakeEffect() public {
        handler.fund(1e8);
        handler.sweep();
        handler.processLighter(type(uint64).max);
        handler.finishWithdrawals();
        handler.collect();
        handler.movePrice(170_000);
        handler.trade(100, false, 10_100, 9900);
        handler.trade(100, true, 9900, 10_100);
        handler.deposit(0);
        handler.withdrawWithKey(5e6);
        handler.report();
        handler.finishWithdrawals();
        handler.payVault(type(uint256).max);
        handler.giveToVault(1e6, 1e15);
        handler.giveToLighter(1e6);
        handler.collect();
        handler.fund(-2e8);

        assertEq(handler.done("opened sweep"), 1);
        assertEq(handler.done("filled trade"), 2);
        assertEq(handler.done("sent deposit"), 1);
        assertEq(handler.done("collected"), 2);
        Book memory b = vault.book();
        assertLt(b.adjustment, 0, "more than the box");
        assertLt(handler.lowestIndex(), 0);
    }
}

/// @notice The same with an open round: 1 unit enters, 0.5 leaves with a tenth of the shares.
contract VaultBookInRoundInvariantTest is VaultBookInvariantTest {
    function _openRound(uint48 account) internal override {
        Book memory entry = _part(account, 10_000);
        Book memory leaving = _part(account, 5000);
        (entry.capitalCash, entry.boxCash) = (30e6, 1e6);
        leaving.boxCash = 2e6;
        usdg.mint(address(vault), 33e6);
        vault.setRoundBooks(entry, leaving, 1000e18);
    }

    /// @dev Short with as much of the asset. Its collateral comes through a deposit of the vault.
    function _part(uint48 account, uint256 lots) private returns (Book memory part) {
        (, uint256 notional) = lighter.trade(account, true, lots, START_PRICE);
        assertEq(notional, lots * START_PRICE);
        uint256 amount = lots * market.shortLot();
        asset.mint(address(vault), amount);
        (part.asset, part.shortSize) = (amount, amount);
        part.shortNotional = int256(notional);
        Book memory b = vault.book();
        part.collateral = int256(notional / 2);
        b.collateral -= part.collateral;
        vault.setBook(b);
    }
}
