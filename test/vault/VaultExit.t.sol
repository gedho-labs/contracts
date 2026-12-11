// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {
    Book,
    Command,
    CommandKind,
    Status,
    WithdrawalPurpose,
    WithdrawalTicket
} from "../../src/types/GedhoTypes.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

/// @notice Leaving shares take their part of the vault, close it, and are paid.
contract VaultExitTest is VaultEntrySetup {
    struct Before {
        int256 nav;
        uint256 supply;
        int256 box;
    }

    address internal holder = makeAddr("gedho.holder");

    function _snapshot() internal view returns (Before memory s) {
        s.nav = vault.nav();
        s.supply = vault.effectiveSupply();
        s.box = _box(vault.book());
    }

    function _box(Book memory b) internal pure returns (int256) {
        return int256(b.boxCash) + b.boxReceivable;
    }

    /// @dev I3: the others lose nothing. I2: the box for each share does not shrink.
    function _checkOthers(Before memory s) internal view {
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();
        assertGe(nav * int256(s.supply), s.nav * int256(supply), "I3");
        int256 box = _box(vault.book());
        assertGe(box * int256(s.supply), s.box * int256(supply), "I2");
        assertGe(box, 0, "T2");
    }

    /// @dev The queue holds the leaving shares.
    function _beginExit(uint256 shares) internal returns (uint256) {
        _hand(shares);
        vm.prank(queue);
        return vault.beginExit(HOUR, shares);
    }

    function _hand(uint256 shares) internal {
        vm.prank(holder);
        vault.transfer(queue, shares);
    }

    function _beginFails(uint256 shares, bytes memory reason) internal {
        _hand(shares);
        vm.prank(queue);
        vm.expectRevert(reason);
        vault.beginExit(HOUR, shares);
    }

    function _finalize() internal returns (uint256 sharesReturned, uint256 usdgAmount) {
        vm.prank(queue);
        return vault.finalizeExit(HOUR);
    }

    /// @dev A Funding Box of `amount`, half in the vault.
    function _addBox(uint256 amount) internal {
        Book memory b = vault.book();
        b.boxCash += amount / 2;
        b.boxReceivable += int256(amount - amount / 2);
        vault.setBook(b);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + amount / 2);
    }

    // ---------------------------------------------------------------- begin

    function test_onlyTheQueue() public {
        vm.expectRevert(IVaultErrors.NotQueue.selector);
        vault.beginExit(HOUR, 1e18);
        vm.expectRevert(IVaultErrors.NotQueue.selector);
        vault.finalizeExit(HOUR);
    }

    function test_beginTakesThePart() public {
        _addBox(100e6);
        Book memory v = vault.book();
        uint256 supply = vault.effectiveSupply();
        Before memory s = _snapshot();
        uint256 shares = supply / 10;

        _hand(shares);
        vm.expectEmit(address(vault));
        emit IVaultEvents.ExitStarted(HOUR, shares);
        vm.prank(queue);
        uint256 commandId = vault.beginExit(HOUR, shares);

        Book memory l = _leaving();
        uint256 size = v.shortSize / 10 / lot * lot;
        assertEq(l.shortSize, size);
        assertEq(l.asset, Math.mulDiv(size, v.asset, v.shortSize));
        uint256 box = Math.mulDiv(shares, uint256(_box(v)), supply);
        assertEq(l.boxCash, Math.mulDiv(shares, v.boxCash, supply));
        assertEq(_box(l), int256(box));
        assertLe(l.collateral, (v.collateral + v.shortNotional) / 10);
        assertEq(vault.leavingShares(), shares);
        assertEq(vault.effectiveSupply(), supply - shares);
        _checkOthers(s);

        Command memory c = vault.command(commandId);
        assertEq(uint8(c.kind), uint8(CommandKind.Exit));
        assertFalse(c.opensShort);
        assertEq(c.size, size);
        assertTrue(c.sellsAsset);
        assertEq(c.assetLimit, l.asset);
        assertFalse(c.reported);
        assertEq(c.deadline, HOUR + 25 minutes);
    }

    /// @dev Rounding the short to a lot moves value when the asset differs from the short. The cash
    /// of the leaving part pays for it.
    /// The box may also owe Lighter.
    function testFuzz_beginNeverCostsTheOthers(
        uint256 shares,
        uint256 price,
        uint256 less,
        uint256 owed
    ) public {
        _addBox(37e6);
        Book memory b = vault.book();
        b.asset -= bound(less, 0, 3 * lot);
        b.boxReceivable = owed % 2 == 0 ? b.boxReceivable : -int256(bound(owed, 0, b.boxCash));
        vault.setBook(b);
        shares = bound(shares, 1, vault.balanceOf(holder));
        uint32 cents = uint32(bound(price, START_PRICE / 2, START_PRICE * 2));
        _setPrice(cents);
        vault.setGoodPrice(uint256(cents) * 1e6);
        Before memory s = _snapshot();
        _hand(shares);
        vm.prank(queue);
        if (vault.beginExit(HOUR, shares) == 0) {
            assertEq(vault.effectiveSupply(), s.supply, "nothing is set apart");
            return;
        }
        _checkOthers(s);
        Book memory l = _leaving();
        assertGe(_box(l), 0, "T2 of the leaving book");
        assertLe(_box(l), s.box * int256(shares) / int256(s.supply), "no more than its part");
    }

    function test_belowOneLotWaits() public {
        Book memory v = vault.book();
        uint256 shares = Math.mulDiv(lot, vault.effectiveSupply(), v.shortSize) - 1;
        assertEq(_beginExit(shares), 0);
        assertEq(vault.leavingShares(), 0);
        assertEq(vault.book().shortSize, v.shortSize);
        assertEq(vault.openCommands().length, 0);
    }

    function test_withoutAShortTheCommandIsDone() public {
        Book memory b = vault.book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vault.setBaseStatus(Status.NoShort);
        uint256 supply = vault.effectiveSupply();
        uint256 shares = supply / 4;

        uint256 commandId = _beginExit(shares);

        Command memory c = vault.command(commandId);
        assertEq(c.size, 0);
        assertTrue(c.reported);
        assertEq(c.assetLimit, Math.mulDiv(shares, b.asset, supply));
    }

    function test_beginRefusedWhileHeld() public {
        vault.setHeld(true);
        _beginFails(
            1000e18, abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Held)
        );
    }

    function test_beginWaitsForACommandOfTheVault() public {
        Command memory c;
        c.kind = CommandKind.Adjust;
        vault.issueCommand(c);
        _beginFails(1000e18, abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, 1));
    }

    function test_oneExitAtATime() public {
        _beginExit(1000e18);
        _beginFails(1000e18, abi.encodeWithSelector(IVaultErrors.RoundOpen.selector, HOUR));
    }

    // ---------------------------------------------------------------- finalize

    function test_finalizeWaitsForTheReport() public {
        _beginExit(1000e18);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, 1));
        _finalize();
        vm.prank(queue);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, 1));
        vault.finalizeExit(HOUR + 1 hours);
    }

    function test_finalizeWaitsForTheSale() public {
        _beginExit(1000e18);
        Command memory c = vault.command(1);
        vault.fillExit(c.size, Math.mulDiv(c.size, PRICE, scale), true);
        uint256 left = _leaving().asset;
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AssetTradeIncomplete.selector, left));
        _finalize();
        // Less than a lot stays with the vault.
        _sellExit(left - lot + 1, PRICE);
        uint256 vaultAsset = vault.book().asset;
        _finalize();
        assertEq(vault.book().asset, vaultAsset + lot - 1);
    }

    function test_closedExitIsPaid() public {
        _addBox(100e6);
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        Before memory s = _snapshot();
        uint256 supply = vault.totalSupply();
        _closeExit(type(uint256).max, PRICE, PRICE);
        Book memory l = _leaving();
        uint256 inVault = l.capitalCash + l.boxCash;
        uint256 atLighter = uint256(l.collateral + l.shortNotional + l.boxReceivable);

        vm.expectEmit(address(vault));
        emit IVaultEvents.ExitFinished(HOUR, shares, inVault + atLighter);
        (uint256 returned, uint256 paid) = _finalize();

        assertEq(returned, 0);
        assertEq(paid, inVault + atLighter);
        assertApproxEqRel(paid, 1000e6 + 10e6, 0.001e18, "a tenth of the vault and its box");
        assertEq(vault.totalSupply(), supply - shares, "burned");
        assertEq(vault.balanceOf(queue), 0);
        assertEq(usdg.balanceOf(queue), inVault);
        WithdrawalTicket memory t = vault.ticket(vault.tickets());
        assertEq(uint8(t.purpose), uint8(WithdrawalPurpose.ExitPayout));
        assertEq(t.ref, HOUR);
        assertEq(t.amount, atLighter);
        assertEq(vault.leavingShares(), 0);
        assertEq(vault.openCommands().length, 0);
        _checkOthers(s);
    }

    /// @dev A worse price for the close and the sale costs only the one who leaves.
    function test_costIsBorneByTheLeaving() public {
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        Before memory s = _snapshot();
        _closeExit(type(uint256).max, PRICE * 101 / 100, PRICE * 99 / 100);
        (, uint256 paid) = _finalize();
        // A tenth of the vault, less 1% of a short and an asset of two thirds of it each.
        assertApproxEqRel(paid, 986_666_667, 0.001e18);
        assertEq(vault.nav(), s.nav, "the vault did not move");
        _checkOthers(s);
    }

    /// @dev What is not closed joins again, for at most its part of the shares.
    function test_partlyClosedExitReturnsShares() public {
        _addBox(100e6);
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        Before memory s = _snapshot();
        uint256 size = vault.command(1).size;
        uint256 closed = size / lot / 2 * lot;
        vault.fillExit(closed, Math.mulDiv(closed, PRICE, scale, Math.Rounding.Ceil), true);
        Book memory v = vault.book();
        uint256 keep = Math.mulDiv(size - closed, v.asset, v.shortSize, Math.Rounding.Ceil);
        _sellExit(_leaving().asset - keep, PRICE);
        uint256 supply = vault.totalSupply();

        (uint256 returned, uint256 paid) = _finalize();

        assertLe(returned, shares * (size - closed) / size);
        assertApproxEqRel(returned, shares * (size - closed) / size, 0.001e18);
        assertApproxEqRel(paid, Math.mulDiv(1010e6, closed, size), 0.002e18);
        assertEq(vault.totalSupply(), supply - (shares - returned));
        assertEq(vault.balanceOf(queue), returned);
        assertEq(vault.book().shortSize, v.shortSize + size - closed);
        _checkOthers(s);
    }

    /// @dev The asset was sold although the short stayed. USDG takes its place.
    function test_assetSoldWithoutTheClose() public {
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        Before memory s = _snapshot();
        vault.fillExit(0, 0, true);
        _sellExit(_leaving().asset, PRICE);
        (uint256 returned,) = _finalize();
        assertApproxEqRel(returned, shares, 0.001e18);
        _checkOthers(s);
    }

    function test_returnWaitsForACommandOfTheVault() public {
        _beginExit(1000e18);
        vault.fillExit(0, 0, true);
        Command memory c;
        c.kind = CommandKind.Align;
        vault.issueCommand(c);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, 2));
        _finalize();
    }

    /// @dev The vault lost its short, the leaving book still has one. It joins at one and a half times
    /// the value of its short.
    function test_returnAfterTheVaultLostItsShort() public {
        _addBox(100e6);
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        vault.fillExit(0, 0, true);
        Book memory v = vault.book();
        vault.closeShort(v.shortSize, uint256(v.shortNotional));
        Before memory s = _snapshot();

        (uint256 returned,) = _finalize();

        assertGt(returned, 0);
        assertLe(returned, shares);
        _checkOthers(s);
    }

    /// @dev In an emergency the rest of the short is closed before anything is final.
    function test_emergencyWaitsForTheClose() public {
        _beginExit(1000e18);
        vault.fillExit(0, 0, true);
        vault.setBaseStatus(Status.Emergency);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Emergency)
        );
        _finalize();
        uint256 size = vault.command(1).size;
        vault.fillExit(size, Math.mulDiv(size, PRICE, scale), true);
        _sellExit(_leaving().asset, PRICE);
        _finalize();
    }

    /// @dev A loss above all of its USDG is paid as nothing, and the vault bears the rest.
    function test_lossAboveItsMoneyPaysNothing() public {
        uint256 shares = vault.effectiveSupply() / 10;
        _beginExit(shares);
        Before memory s = _snapshot();
        uint256 size = vault.command(1).size;
        // The short was closed at three times the price, the asset sold at the price.
        vault.fillExit(size, Math.mulDiv(size, 3 * PRICE, scale), true);
        _sellExit(_leaving().asset, PRICE);
        Book memory l = _leaving();
        int256 owed = l.collateral + l.shortNotional;
        assertLt(owed + int256(l.capitalCash), 0);

        (, uint256 paid) = _finalize();

        assertEq(paid, 0);
        assertEq(usdg.balanceOf(queue), 0);
        assertEq(vault.nav(), s.nav + owed + int256(l.capitalCash));
    }
}
