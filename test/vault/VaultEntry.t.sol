// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, Status} from "../../src/types/GedhoTypes.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

contract VaultEntryTest is VaultEntrySetup {
    function test_onlyTheQueue() public {
        vm.expectRevert(IVaultErrors.NotQueue.selector);
        vm.prank(stranger);
        vault.beginEntry(HOUR, 100e6, 0);
    }

    /// @dev 1,000 USD for a vault of 10,000 USD: a tenth of its short, and the asset bought for it.
    function test_usdgBecomesShortAssetAndCollateral() public {
        Book memory v = vault.book();
        uint256 nav = uint256(vault.nav());
        uint256 size = 1000e6 * v.shortSize / nav / lot * lot;
        uint256 target = Math.mulDiv(1000e6, v.asset, nav, Math.Rounding.Ceil);
        uint256 reserve =
            Math.mulDiv(target, PRICE * _swapTolerance(), scale * TOLERANCE, Math.Rounding.Ceil);
        uint256 sentBefore = vault.totalSent();

        _fund(1000e6, 0);
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandIssued(
            1, CommandKind.Entry, true, size, false, target, HOUR + 25 minutes
        );
        vm.expectEmit(address(vault));
        emit IVaultEvents.EntryStarted(HOUR, 1000e6, 0, 1000e6);
        vm.prank(queue);
        (uint256 id, uint256 value, uint256 price) = vault.beginEntry(HOUR, 1000e6, 0);

        assertEq(id, 1);
        assertEq(value, 1000e6);
        assertEq(price, PRICE);
        Command memory c = vault.command(id);
        assertEq(uint8(c.kind), uint8(CommandKind.Entry));
        assertTrue(c.opensShort);
        assertFalse(c.sentByContract);
        assertEq(c.issuedAt, HOUR + 10 minutes);
        assertEq(c.deadline, HOUR + 25 minutes);
        assertEq(c.size, size);
        assertFalse(c.sellsAsset);
        assertEq(c.assetLimit, target);
        assertEq(vault.openCommands().length, 1);

        assertEq(_entry().capitalCash, 1000e6);
        assertEq(vault.totalSent(), sentBefore, "the collateral is sent apart");
        assertEq(usdg.balanceOf(queue), 0);

        assertEq(vault.depositCollateral(), 1000e6 - reserve);
        Book memory e = _entry();
        assertEq(e.capitalCash, reserve);
        assertEq(e.collateral, int256(1000e6 - reserve));
        assertEq(vault.totalSent(), sentBefore + 1000e6 - reserve);
        assertEq(abi.encode(vault.book()), abi.encode(v), "the vault is untouched");
    }

    /// @dev The asset of 1,000 USD is more than the vault holds for that value. The rest is sold.
    function test_assetIsSoldDownToItsPart() public {
        uint256 amount = 1000e6 * scale / PRICE;
        Book memory v = vault.book();
        uint256 nav = uint256(vault.nav());
        uint256 value = Math.mulDiv(amount, PRICE, scale, Math.Rounding.Ceil);
        uint256 target = Math.mulDiv(value, v.asset, nav, Math.Rounding.Ceil);
        uint256 sentBefore = vault.totalSent();

        (uint256 id, uint256 entryValue,) = _begin(0, amount);

        assertEq(entryValue, value);
        Command memory c = vault.command(id);
        assertEq(c.size, value * v.shortSize / nav / lot * lot);
        assertTrue(c.sellsAsset);
        assertEq(c.assetLimit, amount - target);
        Book memory e = _entry();
        assertEq(e.asset, amount);
        assertEq(e.capitalCash, 0);
        assertEq(vault.totalSent(), sentBefore, "nothing to deposit yet");
        assertEq(asset.balanceOf(queue), 0);
    }

    /// @dev Depositors of the asset count it at the lower price, so they take nothing from others.
    function test_lowerPoolPriceCounts() public {
        vault.setPoolPrice(1590e8);
        uint256 amount = unit;
        (, uint256 value, uint256 price) = _begin(100e6, amount);
        assertEq(price, 1590e8);
        assertEq(value, 100e6 + Math.mulDiv(amount, 1590e8, scale, Math.Rounding.Ceil));
    }

    function test_higherPoolPriceDoesNotCount() public {
        vault.setPoolPrice(1610e8);
        (,, uint256 price) = _begin(100e6, 0);
        assertEq(price, PRICE);
    }

    /// @dev USDG buys no more than it can at the worst price. It happens when the vault is almost only
    /// asset.
    function test_purchaseIsLimitedByTheUsdg() public {
        Book memory v = vault.book();
        v.adjustment = 1e6 - vault.equity();
        vault.setBook(v);
        (uint256 id,,) = _begin(1000e6, 0);
        Command memory c = vault.command(id);
        assertFalse(c.sellsAsset);
        uint256 affordable = Math.mulDiv(1000e6, scale * TOLERANCE, PRICE * _swapTolerance());
        assertLt(affordable, Math.mulDiv(1000e6, v.asset, uint256(vault.nav())));
        assertEq(c.assetLimit, affordable);
        assertEq(_entry().capitalCash, 1000e6, "all of it is kept");
    }

    function test_partOfTheBoxStaysInTheVault() public {
        Book memory v = vault.book();
        v.boxReceivable = 30e6;
        vault.setBook(v);
        uint256 amount = 1000e6 * scale / PRICE;
        (uint256 id,,) = _begin(500e6, amount);
        Command memory c = vault.command(id);
        uint256 box = Math.mulDiv(c.size, 30e6, v.shortSize, Math.Rounding.Ceil);
        assertTrue(c.sellsAsset);
        vault.depositCollateral();
        assertEq(_entry().capitalCash, box);
        assertEq(_entry().collateral, int256(500e6 - box));
    }

    /// @dev Lighter refuses less than one USDG.
    function test_smallRestStaysInTheVault() public {
        uint256 target =
            Math.mulDiv(3e6, vault.book().asset, uint256(vault.nav()), Math.Rounding.Ceil);
        uint256 reserve =
            Math.mulDiv(target, PRICE * _swapTolerance(), scale * TOLERANCE, Math.Rounding.Ceil);
        assertGt(3e6 - reserve, 0);
        assertLt(3e6 - reserve, P.LIGHTER_MIN_DEPOSIT);
        uint256 sentBefore = vault.totalSent();
        _begin(3e6, 0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
        assertEq(vault.totalSent(), sentBefore);
        assertEq(_entry().capitalCash, 3e6);
        assertEq(_entry().collateral, 0);
    }

    // ---------------------------------------------------------------- deposits later

    function test_depositAfterThePurchase() public {
        (uint256 id,,) = _begin(1000e6, 0);
        Command memory c = vault.command(id);
        Book memory e = _entry();
        uint256 cost = Math.mulDiv(c.assetLimit, PRICE, scale);
        c.assetTraded = c.assetLimit;
        c.usdgTraded = cost;
        vault.setCommand(id, c);
        e.asset += c.assetLimit;
        e.capitalCash -= cost;
        vault.setRoundBooks(e, _leaving(), 0);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) - cost);

        uint256 sentBefore = vault.totalSent();
        assertEq(vault.depositCollateral(), e.capitalCash);
        assertEq(vault.totalSent(), sentBefore + e.capitalCash);
        assertEq(_entry().capitalCash, 0);
        assertEq(_entry().collateral, e.collateral + int256(e.capitalCash));
    }

    function test_nothingIsDepositedAfterTheReport() public {
        (uint256 id,,) = _begin(1000e6, 0);
        Command memory c = vault.command(id);
        c.assetTraded = c.assetLimit;
        c.reported = true;
        vault.setCommand(id, c);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
    }

    function test_withoutPriceTheUsdgWaits() public {
        (uint256 id,,) = _begin(1000e6, 0);
        Command memory c = vault.command(id);
        c.assetTraded = c.assetLimit / 2;
        vault.setCommand(id, c);
        vault.setGoodPrice(0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
    }

    // ---------------------------------------------------------------- waiting

    function _defers() internal {
        _fund(1000e6, unit);
        uint256 sentBefore = vault.totalSent();
        Book memory v = vault.book();
        vm.prank(queue);
        (uint256 id, uint256 value, uint256 price) = vault.beginEntry(HOUR, 1000e6, unit);
        assertEq(id, 0);
        assertEq(value, 0);
        assertEq(price, 0);
        assertEq(usdg.balanceOf(queue), 1000e6, "nothing is taken");
        assertEq(asset.balanceOf(queue), unit);
        assertEq(vault.totalSent(), sentBefore);
        assertEq(abi.encode(vault.book()), abi.encode(v));
        Book memory none;
        assertEq(abi.encode(_entry()), abi.encode(none));
        assertEq(vault.entryCommand(), 0);
    }

    function test_waitsWhenHeld() public {
        vault.setHeld(true);
        _defers();
    }

    function test_waitsWithoutShort() public {
        vault.setBaseStatus(Status.NoShort);
        _defers();
    }

    function test_waitsInAnEmergency() public {
        vault.setBaseStatus(Status.Emergency);
        _defers();
    }

    function test_waitsWithoutPoolPrice() public {
        vault.setPoolPrice(0);
        _defers();
    }

    function test_waitsWithoutAShortInTheBooks() public {
        Book memory v = vault.book();
        v.shortSize = 0;
        v.shortNotional = 0;
        vault.setBook(v);
        _defers();
    }

    function test_waitsWhenNothingIsLeft() public {
        Book memory v = vault.book();
        v.adjustment = -int256(uint256(vault.nav()));
        vault.setBook(v);
        _defers();
    }

    function test_waitsWhenTheShortOwnsNothing() public {
        Book memory v = vault.book();
        int256 equity = vault.equity();
        v.adjustment = -equity;
        v.capitalCash = 0;
        vault.setBook(v);
        assertGt(vault.nav(), 0);
        _defers();
    }

    function test_waitsForACommandOfTheVault() public {
        Command memory c;
        c.kind = CommandKind.Adjust;
        vault.issueCommand(c);
        _defers();
    }

    function test_commandOfARoundDoesNotStopIt() public {
        Command memory c;
        c.kind = CommandKind.Exit;
        vault.issueCommand(c);
        (uint256 id,,) = _begin(1000e6, 0);
        assertEq(id, 2);
    }

    /// @dev Less than one lot is given back.
    function test_smallerThanALotIsGivenBack() public {
        uint256 smallest =
            Math.mulDiv(lot, uint256(vault.nav()), vault.book().shortSize, Math.Rounding.Ceil);
        _fund(smallest - 1, 0);
        vm.prank(queue);
        (uint256 id,,) = vault.beginEntry(HOUR, smallest - 1, 0);
        assertEq(id, 0);
        assertEq(usdg.balanceOf(queue), smallest - 1);
        assertEq(vault.openCommands().length, 0);
        (id,,) = _begin(smallest, 0);
        assertEq(id, 1, "one more unit is enough");
    }

    /// @dev A Lighter that refuses deposits does not stop the round, so exits still go on.
    function test_refusedDepositDoesNotStopTheEntry() public {
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.deposit.selector), "changed"
        );
        (uint256 id,,) = _begin(1000e6, 0);
        assertEq(id, 1);
        assertEq(_entry().capitalCash, 1000e6);
        vm.expectRevert(bytes("changed"));
        vault.depositCollateral();
    }

    /// @dev The books of an entry that is not final are never overwritten.
    function test_oneEntryAtATime() public {
        _begin(1000e6, 0);
        _fund(1000e6, 0);
        vm.prank(queue);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RoundOpen.selector, HOUR));
        vault.beginEntry(HOUR + 1 hours, 1000e6, 0);
    }
}
