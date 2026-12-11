// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {
    Book,
    Command,
    CommandKind,
    Status,
    WithdrawalPurpose
} from "../../src/types/GedhoTypes.sol";
import {StandInQueue} from "./StandInQueue.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

/// @notice An entry that became a position joins the vault, and the rest goes back.
contract VaultEntryFinalizeTest is VaultEntrySetup {
    struct Before {
        int256 nav;
        uint256 supply;
        int256 box;
        Book vault;
    }

    function _snapshot() internal view returns (Before memory s) {
        s.nav = vault.nav();
        s.supply = vault.effectiveSupply();
        s.box = int256(vault.book().boxCash) + vault.book().boxReceivable;
        s.vault = vault.book();
    }

    function _finalize()
        internal
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset)
    {
        vm.prank(queue);
        return vault.finalizeEntry(HOUR);
    }

    /// @dev I3: the others lose nothing. I2: the box for each share does not shrink.
    function _checkOthers(Before memory s) internal view {
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();
        assertGe(nav * int256(s.supply), s.nav * int256(supply), "I3");
        int256 box = int256(vault.book().boxCash) + vault.book().boxReceivable;
        assertGe(box * int256(s.supply), s.box * int256(supply), "I2");
        assertGe(box, 0, "T2");
    }

    // ---------------------------------------------------------------- access

    function test_onlyTheQueue() public {
        vm.expectRevert(IVaultErrors.NotQueue.selector);
        vault.finalizeEntry(HOUR);
    }

    function test_unknownRound() public {
        vm.prank(queue);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, 0));
        vault.finalizeEntry(HOUR);
        _begin(1000e6, 0);
        vm.prank(queue);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, 1));
        vault.finalizeEntry(HOUR + 1 hours);
    }

    function test_waitsForTheReports() public {
        _begin(1000e6, 0);
        vault.fillEntry(lot, Math.mulDiv(lot, PRICE, scale), false);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, 1));
        _finalize();
    }

    function test_waitsWhileHeld() public {
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        vault.setHeld(true);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Held));
        _finalize();
    }

    function test_waitsForACommandOfTheVault() public {
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        Command memory c;
        c.kind = CommandKind.Align;
        vault.issueCommand(c);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, 2));
        _finalize();
    }

    /// @dev In an emergency the short of the entry is closed again before anything is final.
    function test_emergencyWaitsForTheClose() public {
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        vault.setBaseStatus(Status.Emergency);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Emergency)
        );
        _finalize();
    }

    // ---------------------------------------------------------------- joins

    function test_filledEntryJoins() public {
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        Book memory e = _entry();
        Before memory s = _snapshot();
        uint256 size = e.shortSize;

        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandFinished(1);
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = _finalize();

        _checkOthers(s);
        assertLe(shares, size * s.supply / s.vault.shortSize, "no more than its short");
        // One FV for one USD, less what rounding to a lot left behind.
        assertApproxEqRel(shares, 1000e18 - refundUsdg * 1e12, 0.001e18);
        assertEq(vault.balanceOf(queue), shares);
        // The short is rounded down to a lot, so a little of the asset goes back.
        assertLt(refundAsset, lot);
        Book memory v = vault.book();
        assertEq(v.shortSize, s.vault.shortSize + size);
        assertEq(v.asset, s.vault.asset + e.asset - refundAsset);
        assertEq(v.asset * s.vault.shortSize, s.vault.asset * v.shortSize, "asset fits the short");
        Book memory none;
        assertEq(abi.encode(_entry()), abi.encode(none));
        assertEq(vault.entryCommand(), 0);
        assertEq(vault.openCommands().length, 0);
        assertTrue(vault.command(1).finished);
    }

    /// @dev Half of the short is filled: half of the shares, and the rest of the money goes back.
    function test_partlyFilledEntry() public {
        _begin(1000e6, 0);
        uint256 half = _allFilled() / 2;
        _execute(half, PRICE, PRICE);
        Before memory s = _snapshot();
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = _finalize();
        _checkOthers(s);
        assertApproxEqRel(shares, 500e18, 0.01e18);
        assertApproxEqRel(refundUsdg, 500e6 - _assetLeftValue(refundAsset), 0.02e18);
        // The asset that was bought for the other half goes back as it is.
        assertGt(refundAsset, 0);
        assertEq(asset.balanceOf(queue), refundAsset);
    }

    /// @dev Money of the refund in the vault goes at once. What is at Lighter needs a ticket.
    function test_refundAtLighterNeedsATicket() public {
        _begin(1000e6, 0);
        _execute(_allFilled() / 2, PRICE, PRICE);
        Book memory e = _entry();
        uint256 queueCash = usdg.balanceOf(queue);
        (, uint256 refundUsdg,) = _finalize();
        uint256 inVault = usdg.balanceOf(queue) - queueCash;
        uint256 atLighter = refundUsdg - inVault;
        assertGt(atLighter, 0);
        assertLe(inVault, e.capitalCash);
        assertEq(uint8(vault.ticket(1).purpose), uint8(WithdrawalPurpose.EntryRefund));
        assertEq(vault.ticket(1).ref, HOUR);
        assertEq(vault.ticket(1).amount, atLighter);

        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        vault.collect();
        assertEq(usdg.balanceOf(queue), queueCash + refundUsdg);
        StandInQueue.Funding memory f = standIn.fundings()[0];
        assertEq(f.hour, HOUR);
        assertEq(f.refundUsdg, atLighter);
    }

    function test_unfilledEntryGoesBack() public {
        uint256 amount = unit / 4;
        _begin(500e6, amount);
        _execute(0, PRICE, PRICE);
        Book memory e = _entry();
        Before memory s = _snapshot();
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = _finalize();
        assertEq(shares, 0);
        assertEq(refundAsset, e.asset);
        assertEq(refundUsdg, e.capitalCash + uint256(e.collateral));
        assertEq(abi.encode(vault.book()), abi.encode(s.vault), "the vault is untouched");
        assertEq(vault.nav(), s.nav);
    }

    /// @dev A short that was closed again at a loss larger than the USDG: the asset pays for it.
    function test_lossLargerThanTheUsdg() public {
        uint256 amount = unit;
        _begin(0, amount);
        Book memory e = _entry();
        e.adjustment = -1000e6;
        vault.setRoundBooks(e, _emptyLeaving(), 0);
        vault.fillEntry(0, 0, true);
        Before memory s = _snapshot();
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = _finalize();
        assertEq(shares, 0);
        assertEq(refundUsdg, 0);
        uint256 kept = Math.mulDiv(1000e6, scale, PRICE, Math.Rounding.Ceil);
        assertEq(refundAsset, amount - kept);
        assertEq(vault.book().asset, s.vault.asset + kept);
        assertEq(vault.book().collateral, s.vault.collateral - 1000e6);
    }

    function test_emergencyRefundsAClosedShort() public {
        _begin(1000e6, 0);
        _execute(0, PRICE, PRICE);
        vault.setBaseStatus(Status.Emergency);
        (uint256 shares,,) = _finalize();
        assertEq(shares, 0);
    }

    // ---------------------------------------------------------------- asset

    function test_waitsForThePurchase() public {
        _begin(1000e6, 0);
        Command memory c = _command();
        vault.fillEntry(c.size, Math.mulDiv(c.size, PRICE, scale), true);
        vm.expectRevert();
        _finalize();
        vm.warp(c.deadline + P.ENTRY_ASSET_PATIENCE);
        vm.expectRevert();
        _finalize();

        vm.warp(c.deadline + P.ENTRY_ASSET_PATIENCE + 1);
        Before memory s = _snapshot();
        (uint256 shares,,) = _finalize();
        _checkOthers(s);
        assertGt(shares, 0);
        assertEq(vault.book().asset, s.vault.asset, "without asset");
    }

    function test_lessThanALotOfAssetIsIgnored() public {
        _begin(1000e6, 0);
        Command memory c = _command();
        uint256 missing = lot - 1;
        uint256 cost = Math.mulDiv(c.assetLimit - missing, PRICE, scale, Math.Rounding.Ceil);
        vault.tradeEntryAsset(false, c.assetLimit - missing, cost);
        deal(
            address(asset), address(vault), asset.balanceOf(address(vault)) + c.assetLimit - missing
        );
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) - cost);
        vault.fillEntry(c.size, Math.mulDiv(c.size, PRICE, scale), true);
        Before memory s = _snapshot();
        _finalize();
        _checkOthers(s);
    }

    function test_waitsForTheSaleOfExtraAsset() public {
        uint256 amount = 1000e6 * scale / PRICE;
        _begin(0, amount);
        Command memory c = _command();
        vault.fillEntry(c.size, Math.mulDiv(c.size, PRICE, scale), true);
        Book memory v = vault.book();
        uint256 need = Math.mulDiv(c.size, v.asset, v.shortSize, Math.Rounding.Ceil);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.AssetTradeIncomplete.selector, amount - need)
        );
        _finalize();
        _tradeToNeed(PRICE);
        Before memory s = _snapshot();
        _finalize();
        _checkOthers(s);
    }

    // ---------------------------------------------------------------- box

    function test_boxComesAlong() public {
        Book memory v = vault.book();
        v.boxReceivable = 30e6;
        vault.setBook(v);
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        Before memory s = _snapshot();
        _finalize();
        _checkOthers(s);
        assertGt(int256(vault.book().boxCash) + vault.book().boxReceivable, 30e6);
    }

    /// @dev A series opened at `index0` and funding came since. The box covers the Yield of every share,
    /// also after a large deposit joins in the middle of the series.
    function test_depositInTheMiddleOfASeries() public {
        int256 index0 = vault.fundingIndex();
        vault.applyFunding(HOUR, 40e6);
        assertGe(_box(), _rights(index0));

        _begin(5000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        vault.applyFunding(HOUR + 1 hours, 10e6);
        assertGe(_box(), _rights(index0), "with the entry in its own book");
        _finalize();
        assertGe(_box(), _rights(index0), "after the entry joined");
        assertGt(vault.effectiveSupply(), 14_900e18);
    }

    function _box() private view returns (int256) {
        return int256(vault.book().boxCash) + vault.book().boxReceivable;
    }

    /// @dev Yield earned since `index0` by all shares.
    function _rights(int256 index0) private view returns (int256) {
        return (vault.fundingIndex() - index0) * int256(vault.effectiveSupply()) / 1e30;
    }

    /// @dev Too little money for the box: fewer shares, so the box for each share stays.
    function test_smallBoxLimitsTheShares() public {
        Book memory v = vault.book();
        v.boxReceivable = 3000e6;
        v.collateral -= 3000e6;
        vault.setBook(v);
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        Book memory e = _entry();
        e.adjustment = -int256(e.capitalCash) - e.collateral - e.shortNotional + 1e6;
        vault.setRoundBooks(e, _emptyLeaving(), 0);
        Before memory s = _snapshot();
        (uint256 shares,,) = _finalize();
        _checkOthers(s);
        assertLe(shares, Math.mulDiv(1e6, s.supply, uint256(s.box)));
    }

    // ---------------------------------------------------------------- no short in the vault

    function test_joinWhenTheVaultLostItsShort() public {
        _begin(1000e6, 0);
        _execute(_allFilled(), PRICE, PRICE);
        Book memory v = vault.book();
        v.collateral += v.shortNotional - int256(Math.mulDiv(v.shortSize, PRICE, scale));
        v.shortNotional = 0;
        v.shortSize = 0;
        vault.setBook(v);
        Book memory e = _entry();
        Before memory s = _snapshot();
        (uint256 shares,,) = _finalize();
        _checkOthers(s);
        assertGt(shares, 0);
        assertEq(vault.book().shortSize, e.shortSize);
        assertEq(vault.book().asset, s.vault.asset + Math.min(e.asset, e.shortSize));
    }

    // ---------------------------------------------------------------- random

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_othersNeverLose(
        uint256 usdgAmount,
        uint256 assetValue,
        uint256 filled,
        int256 fillMove,
        int256 swapMove,
        uint256 box
    ) public {
        usdgAmount = bound(usdgAmount, 0, 20_000e6);
        assetValue = bound(assetValue, 0, 20_000e6);
        if (usdgAmount + assetValue < 50e6) usdgAmount = 50e6;
        box = bound(box, 0, 200e6);
        Book memory v = vault.book();
        v.boxReceivable = int256(box);
        v.collateral -= int256(box);
        vault.setBook(v);

        (uint256 id,,) = _begin(usdgAmount, assetValue * scale / PRICE);
        if (id == 0) return;
        filled = bound(filled, 0, _allFilled());
        uint256 fillPrice =
            uint256(int256(PRICE) + int256(PRICE) * bound(fillMove, -100, 100) / 10_000);
        uint256 swapPrice =
            uint256(int256(PRICE) + int256(PRICE) * bound(swapMove, -150, 150) / 10_000);
        _execute(filled, fillPrice, swapPrice);
        _tradeToNeed(swapPrice);
        Book memory e = _entry();
        Before memory s = _snapshot();
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = _finalize();

        _checkOthers(s);
        assertLe(shares, e.shortSize * s.supply / s.vault.shortSize, "I3: no more than its short");
        assertLe(refundAsset, e.asset);
        int256 cash = e.collateral + e.shortNotional + e.adjustment + int256(e.capitalCash);
        assertLe(int256(refundUsdg), cash > 0 ? cash : int256(0), "no money appears");
        uint256 recorded = vault.book().capitalCash + vault.book().boxCash;
        assertGe(usdg.balanceOf(address(vault)), recorded, "T3");
    }

    function _assetLeftValue(uint256 amount) private view returns (uint256) {
        return amount * PRICE / scale;
    }

    function _emptyLeaving() private pure returns (Book memory) {}
}
