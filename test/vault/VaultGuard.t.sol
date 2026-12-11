// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ISwapRouter02} from "../../src/interfaces/IUniswapV3.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {BookMath} from "../../src/libraries/BookMath.sol";
import {PositionMath} from "../../src/libraries/PositionMath.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice guard(): who may use it, what it closes and sells in the three books, and that a refused order
/// or a failed sale does not stop it.
contract VaultGuardTest is VaultPositionSetup {
    /// @dev Reports have been silent for more than two hours, and the price is at `usd`.
    function _silent(uint256 usd) internal {
        vm.warp(HOUR + 2 hours + 1);
        _move(usd);
    }

    function _guard() internal returns (uint256 id) {
        vault.guard(0);
        uint256[] memory open = vault.openCommands();
        return open[open.length - 1];
    }

    /// @dev A round book that has its own short, asset and capital.
    function _roundBooks() internal {
        Book memory e;
        e.asset = 1e18;
        e.shortSize = 1e18;
        e.shortNotional = int256(1600e6);
        e.collateral = 1600e6;
        Book memory l;
        l.asset = 0.5e18;
        l.shortSize = 0.5e18;
        l.shortNotional = int256(800e6);
        l.collateral = 800e6;
        vault.setRoundBooks(e, l, 0);
        deal(address(asset), address(vault), _book().asset + e.asset + l.asset);
    }

    // ---------------------------------------------------------------- the conditions

    function test_guardNeedsTheRise() public {
        _silent(2176);
        uint256 trigger = Math.ceilDiv(vault.referencePrice() * 13_600, 10_000);
        assertGt(trigger, 2176e8);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceBelowTrigger.selector, 2176e8, trigger)
        );
        vault.guard(0);
        _move(2177);
        assertGt(_guard(), 0);
    }

    /// @dev Two hours without a valid report is enough.
    function test_guardAfterTwoHoursWithoutReport() public {
        vm.warp(HOUR + 2 hours - 10 minutes);
        _move(2200);
        assertEq(vm.getBlockTimestamp(), HOUR + 2 hours);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RiseNotSustained.selector, 0));
        vault.guard(0);
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(_guard(), 0);
    }

    function test_guardWithoutSilenceNeedsAnEarlierRound() public {
        _move(2177);
        assertLt(vm.getBlockTimestamp(), HOUR + 2 hours);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RiseNotSustained.selector, 0));
        vault.guard(0);
    }

    function test_guardWithTheRiseOfHalfAnHourAgo() public {
        _move(1985);
        (uint80 earlier,,,,) = feed.latestRoundData();
        vm.warp(vm.getBlockTimestamp() + 25 minutes);
        _move(2177);
        // Now the round of 1,985 USD was the price 30 minutes ago.
        assertLt(vm.getBlockTimestamp(), HOUR + 2 hours);
        vault.guard(earlier);
        assertEq(vault.holdReasons(), HoldReason.GUARD);
    }

    function test_guardRefusesAnEarlierRoundThatIsTooLow() public {
        _move(1900);
        (uint80 earlier,,,,) = feed.latestRoundData();
        vm.warp(vm.getBlockTimestamp() + 25 minutes);
        _move(2177);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RiseNotSustained.selector, earlier));
        vault.guard(earlier);
    }

    function test_guardRefusesTheCurrentRoundAsTheEarlierOne() public {
        _move(1985);
        vm.warp(vm.getBlockTimestamp() + 25 minutes);
        _move(2177);
        (uint80 now_,,,,) = feed.latestRoundData();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RiseNotSustained.selector, now_));
        vault.guard(now_);
    }

    function test_guardIsUsedOnce() public {
        _silent(2200);
        _guard();
        vm.expectRevert(IVaultErrors.AlreadyTriggered.selector);
        vault.guard(0);
    }

    function test_guardNeedsTheVaultOnItsShort() public {
        _silent(2200);
        vault.setBaseStatus(Status.NoShort);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.guard(0);
        vault.setBaseStatus(Status.Emergency);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Emergency)
        );
        vault.guard(0);
    }

    function test_guardNeedsAShort() public {
        _silent(2200);
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.guard(0);
    }

    function test_guardNeedsAFreshPrice() public {
        _silent(2200);
        uint256 updatedAt = vm.getBlockTimestamp();
        vm.warp(updatedAt + 25 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, updatedAt));
        vault.guard(0);
    }

    function test_guardStopsWhenLighterStopped() public {
        _silent(2200);
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.guard(0);
    }

    function test_guardRunsDuringAPause() public {
        _silent(2200);
        vm.prank(guardian);
        control.pause();
        assertGt(_guard(), 0);
    }

    // ---------------------------------------------------------------- what it does

    function test_guardClosesAndSellsAndDeposits() public {
        _silent(2200);
        Book memory before = _book();
        uint256 size =
            PositionMath.guardSize(before, _emptyBook(), _emptyBook(), 2200e8, scale, lot);
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector));
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.cancelAllOrders.selector));
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.deposit.selector));
        uint256 id = _guard();

        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.Guard));
        assertTrue(c.sentByContract);
        assertFalse(c.opensShort);
        assertTrue(c.sellsAsset);
        assertEq(c.size, size);
        assertEq(c.deadline, 0);
        assertEq(c.assetLimit, size);
        assertEq(c.assetTraded, size);

        Book memory b = _book();
        assertEq(b.asset, before.asset - size, "the asset of the part is sold");
        assertEq(b.assetToSell, 0, "nothing is left to sell");
        assertEq(b.capitalCash, 0, "the money went to Lighter");
        assertEq(b.collateral, before.collateral + int256(c.usdgTraded));
        assertEq(b.shortSize, before.shortSize, "reports still have to say what was filled");
        assertEq(vault.holdReasons(), HoldReason.GUARD);
        assertEq(uint256(vault.status()), uint256(Status.Held));
    }

    function test_guardCutsTheCommandOfTheOperator() public {
        _move(1985);
        (uint80 earlier,,,,) = feed.latestRoundData();
        vm.warp(HOUR + 40 minutes);
        uint256 adjust = _adjust();
        _move(2177);
        assertGt(vault.command(adjust).deadline, vm.getBlockTimestamp());
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandCut(adjust, uint64(vm.getBlockTimestamp()));
        vault.guard(earlier);
        assertEq(vault.command(adjust).deadline, vm.getBlockTimestamp());
    }

    /// @dev The order of the contract has no deadline, so reports can end it only when it is done.
    function test_guardOrderStaysWhenLighterRefuses() public {
        _silent(2200);
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), "no"
        );
        uint256 id = _guard();
        assertEq(uint256(vault.command(id).kind), uint256(CommandKind.Guard));
        assertEq(vault.holdReasons(), HoldReason.GUARD);
        assertEq(_book().assetToSell, 0, "the asset is still sold");
    }

    /// @dev The short is still closed and the asset still sold. The USDG stays capital of the book in
    /// the vault, and anyone deposits it later.
    function test_guardGoesOnWhenLighterRefusesTheDeposit() public {
        _silent(2200);
        Book memory before = _book();
        uint256 sent = vault.totalSent();
        uint256 usdgBefore = usdg.balanceOf(address(vault));
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.deposit.selector), "no"
        );
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector));
        uint256 id = _guard();

        Command memory c = vault.command(id);
        assertGt(c.usdgTraded, 0, "the asset is still sold");
        Book memory b = _book();
        assertEq(b.assetToSell, 0);
        assertEq(b.capitalCash, before.capitalCash + c.usdgTraded, "the money stays capital");
        assertEq(b.collateral, before.collateral);
        assertEq(vault.totalSent(), sent);
        assertEq(usdg.balanceOf(address(vault)), usdgBefore + c.usdgTraded);
        assertEq(usdg.allowance(address(vault), address(lighter)), 0);
        assertEq(vault.holdReasons(), HoldReason.GUARD);

        vm.clearMockedCalls();
        vm.prank(stranger);
        assertEq(vault.depositCollateral(), before.capitalCash + c.usdgTraded);
        assertEq(_book().collateral, before.collateral + int256(before.capitalCash + c.usdgTraded));
    }

    /// @dev The round books keep their USDG as capital too, and readers are told.
    function test_refusedDepositKeepsTheMoneyOfTheRoundBooks() public {
        _roundBooks();
        _silent(2200);
        (Book memory e, Book memory l) = vault.roundBooks();
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.deposit.selector), "no"
        );
        vm.expectEmit(false, false, false, false, address(vault));
        emit IVaultEvents.RoundBooksUpdated(e, l);
        _guard();

        (Book memory e2, Book memory l2) = vault.roundBooks();
        assertLt(e2.asset, e.asset);
        assertLt(l2.asset, l.asset);
        assertGt(e2.capitalCash, e.capitalCash);
        assertGt(l2.capitalCash, l.capitalCash);
        assertEq(e2.collateral, e.collateral);
        assertEq(l2.collateral, l.collateral);
    }

    function test_guardKeepsWhatItCouldNotSell() public {
        _silent(2200);
        uint256 size =
            PositionMath.guardSize(_book(), _emptyBook(), _emptyBook(), 2200e8, scale, lot);
        vm.mockCallRevert(
            address(router), abi.encodeWithSelector(ISwapRouter02.exactInputSingle.selector), "no"
        );
        uint256 id = _guard();
        Book memory b = _book();
        assertEq(b.assetToSell, size, "left for sellAfterTrigger");
        assertEq(vault.command(id).assetTraded, 0);
        assertEq(vault.holdReasons(), HoldReason.GUARD);
        assertEq(asset.balanceOf(address(vault)), b.asset, "the asset did not move");
    }

    function test_guardWithAPriceThatThePoolDoesNotShare() public {
        _silent(2200);
        pool.setPrice(2000e8);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _setPrice(220_000);
        uint256 size =
            PositionMath.guardSize(_book(), _emptyBook(), _emptyBook(), 2200e8, scale, lot);
        uint256 id = _guard();
        assertEq(_book().assetToSell, size, "no sale at a price that the pool does not confirm");
        assertEq(vault.command(id).assetTraded, 0);
    }

    function test_guardSharesTheReductionByTheShortOfEachBook() public {
        _roundBooks();
        _silent(2200);
        (Book memory e, Book memory l) = vault.roundBooks();
        Book memory v = _book();
        uint256 size = PositionMath.guardSize(v, e, l, 2200e8, scale, lot);
        (uint256 toVault, uint256 toEntry, uint256 toLeaving) =
            PositionMath.share(size, v.shortSize, e.shortSize, l.shortSize, lot);
        uint256 id = _guard();

        Command memory c = vault.command(id);
        assertEq(c.size, size);
        assertEq(c.assetTraded, toVault + toEntry + toLeaving);
        Book memory v2 = _book();
        (Book memory e2, Book memory l2) = vault.roundBooks();
        assertEq(v2.asset, v.asset - toVault);
        assertEq(e2.asset, e.asset - toEntry);
        assertEq(l2.asset, l.asset - toLeaving);
        assertEq(v2.assetToSell + e2.assetToSell + l2.assetToSell, 0);
        // Each book deposited the money of its own sale.
        assertGt(e2.collateral, e.collateral);
        assertGt(l2.collateral, l.collateral);
        assertEq(e2.capitalCash + l2.capitalCash + v2.capitalCash, 0);
    }

    /// @dev A book that has already sold its asset does not stop the others.
    function test_guardWithABookThatHasNoAssetLeft() public {
        _roundBooks();
        (Book memory e, Book memory l) = vault.roundBooks();
        e.asset = 0;
        vault.setRoundBooks(e, l, 0);
        _silent(2200);
        uint256 id = _guard();
        assertGt(vault.command(id).assetTraded, 0);
        (Book memory e2,) = vault.roundBooks();
        assertEq(e2.asset, 0);
        assertEq(e2.assetToSell, 0);
    }

    // ---------------------------------------------------------------- the end of a guard

    function test_finishingTheGuardEndsTheHold() public {
        _silent(2200);
        uint256 id = _guard();
        Command memory c = vault.command(id);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.finishCommand(id);
        _fill(id, c.size, Math.mulDiv(c.size, 2200e8, scale), true);
        vault.finishCommand(id);
        assertEq(vault.holdReasons(), 0);
        assertEq(_book().assetToSell, 0);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
        assertEq(_book().shortSize, _book().asset);
    }

    /// @dev The vault bears the cost of its part of the short only; the books of a round bear their own.
    function test_theCostOfAGuardIsThePartOfTheVault() public {
        _roundBooks();
        _silent(2200);
        (Book memory e, Book memory l) = vault.roundBooks();
        Book memory v = _book();
        uint256 size = PositionMath.guardSize(v, e, l, 2200e8, scale, lot);
        (uint256 toVault,,) = PositionMath.share(size, v.shortSize, e.shortSize, l.shortSize, lot);
        uint256 id = _guard();
        int256 sold = vault.command(id).cost;
        // Bought back 1% above Chainlink.
        _fill(id, size, Math.mulDiv(size, 2222e8, scale), true);
        int256 shortCost = vault.command(id).cost - sold;
        uint256 expected = Math.mulDiv(toVault, 22e8, scale);
        assertApproxEqAbs(uint256(shortCost), expected, 3);
    }

    function _emptyBook() internal pure returns (Book memory b) {
        return b;
    }
}
