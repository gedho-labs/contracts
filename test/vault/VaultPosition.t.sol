// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {BookMath} from "../../src/libraries/BookMath.sol";
import {PositionMath} from "../../src/libraries/PositionMath.sol";
import {
    Book,
    Command,
    CommandKind,
    Fill,
    HoldReason,
    Report,
    ReportKind,
    Status,
    WithdrawalPurpose,
    WithdrawalTicket
} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice The operator keeps the short at 2x: adjustment, alignment, reset and reopening, and what
/// finishing a command does.
contract VaultPositionTest is VaultPositionSetup {
    // ---------------------------------------------------------------- who and when

    function test_onlyTheOperator() public {
        _move(1985);
        vm.startPrank(stranger);
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.startAdjustment();
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.startAlign();
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.prepareReset();
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.startReset();
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.startReopen();
        vm.stopPrank();
    }

    function test_oneCommandOfTheVaultAtATime() public {
        _move(1985);
        uint256 id = _adjust();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        vault.startAdjustment();
    }

    function test_nothingStartsShortlyBeforeTheHour() public {
        _move(1985);
        vm.warp(HOUR + 55 minutes + 1);
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.TooCloseToHour.selector);
        vault.startAdjustment();
        vm.warp(HOUR + 55 minutes);
        assertGt(_adjust(), 0);
    }

    // ---------------------------------------------------------------- adjustment

    function test_adjustmentNeedsTheRise() public {
        uint256 anchor = vault.referencePrice();
        uint256 trigger = Math.ceilDiv(anchor * 12_400, 10_000);
        _move(1984);
        assertLt(_chainlink(), trigger);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceBelowTrigger.selector, 1984e8, trigger)
        );
        vault.startAdjustment();
        _move(1985);
        assertGt(_adjust(), 0);
    }

    function test_adjustmentClosesAndSells() public {
        _move(1985);
        uint256 id = _adjust();
        Command memory c = vault.command(id);
        uint256 size = PositionMath.reduction(_book(), 1985e8, scale, lot);
        assertEq(uint256(c.kind), uint256(CommandKind.Adjust));
        assertFalse(c.opensShort);
        assertTrue(c.sellsAsset);
        assertEq(c.size, size);
        assertEq(c.assetLimit, size);
        assertEq(c.deadline, vm.getBlockTimestamp() + 20 minutes);
        // About 1,600 USD of the short of 8,267 USD.
        assertApproxEqAbs(uint256(BookMath.valueUp(size, 1985e8, scale)), 1600e6, 5e6);
    }

    function test_adjustmentDeadlineIsBeforeTheNextHour() public {
        _move(1985);
        vm.warp(HOUR + 45 minutes);
        assertEq(vault.command(_adjust()).deadline, HOUR + 1 hours - 1);
    }

    /// @dev Adjustment, then the asset is sold and the short closed, and the vault is at 2x again.
    function test_adjustmentBringsTheVaultBackTo2x() public {
        _move(1985);
        uint256 id = _adjust();
        _complete(id);
        vault.depositCollateral();
        vault.finishCommand(id);

        assertEq(uint256(vault.status()), uint256(Status.Normal));
        assertEq(vault.holdReasons(), 0);
        assertEq(vault.openCommands().length, 0);
        Book memory b = _book();
        assertEq(b.asset, b.shortSize, "asset follows the short");
        assertApproxEqAbs(vault.equity(), 3333.4e6, 2e6);
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 0.001e18);
        assertApproxEqRel(vault.referencePrice(), 1985e8, 0.0002e18);
    }

    /// @dev Whatever the rise, once the adjustment is filled the asset is as large as the short, and
    /// nothing holds the vault.
    function testFuzz_adjustmentKeepsTheAssetWithTheShort(uint256 usd) public {
        usd = bound(usd, 1985, 2300);
        _move(usd);
        uint256 id = _adjust();
        _complete(id);
        vault.finishCommand(id);
        Book memory b = _book();
        assertEq(b.asset, b.shortSize);
        assertEq(vault.holdReasons(), 0);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
    }

    function test_adjustmentWithoutRiseOrShort() public {
        _move(1985);
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.startAdjustment();
    }

    /// @dev A difference that lasts half an hour is repaired by anyone, and an adjustment only counts at
    /// the rise of guard().
    function test_afterHalfAnHourAdjustmentNeedsTheGuardRise() public {
        _unbalanced();
        _move(1985);
        vm.warp(HOUR + 41 minutes);
        _setPrice(198_500);
        uint256 anchor = vault.referencePrice();
        uint256 trigger = Math.ceilDiv(anchor * 13_600, 10_000);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceBelowTrigger.selector, 1985e8, trigger)
        );
        vault.startAdjustment();
        _move(2177);
        assertGt(_adjust(), 0);
    }

    // ---------------------------------------------------------------- alignment

    function test_alignNeedsADifference() public {
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.startAlign();
    }

    function test_alignClosesTheExcessShort() public {
        Book memory b = _book();
        b.asset -= GAP + lot / 2;
        vault.setBook(b);
        deal(address(asset), address(vault), b.asset);
        vault.judge();
        uint256 id = _align();
        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.Align));
        assertFalse(c.opensShort);
        assertEq(c.size, GAP + lot, "up to the lot");
        assertEq(c.assetLimit, 0);
    }

    function test_alignSellsTheExcessAsset() public {
        _unbalanced();
        Command memory c = vault.command(_align());
        assertEq(c.size, 0, "no order");
        assertTrue(c.sellsAsset);
        assertEq(c.assetLimit, GAP);
    }

    function test_alignIsForTheFirstHalfHour() public {
        _unbalanced();
        vm.warp(HOUR + 40 minutes + 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Held));
        vault.startAlign();
    }

    function test_alignAndAdjustmentMayRunDuringARound() public {
        _begin(1000e6, 0);
        _unbalanced();
        assertGt(_align(), 0);
    }

    // ---------------------------------------------------------------- finishing

    function test_finishNeedsTheReport() public {
        _move(1985);
        uint256 id = _adjust();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.finishCommand(id);
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, id));
        vault.finishCommand(id);
    }

    function test_finishDoesNotWaitForTheAsset() public {
        _move(1985);
        uint256 id = _adjust();
        Command memory c = vault.command(id);
        _fill(id, c.size, Math.mulDiv(c.size, 1985e8, scale), true);
        vault.finishCommand(id);
        // The short is closed and the asset was not sold: it is a difference for the operator to repair.
        assertEq(uint256(vault.status()), uint256(Status.Held));
        assertEq(vault.holdReasons(), HoldReason.POSITION);
    }

    function test_roundsFinishTheirOwnCommands() public {
        (uint256 id,,) = _begin(1000e6, 0);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, id));
        vault.finishCommand(id);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, 99));
        vault.finishCommand(99);
    }

    /// @dev A command without an order is done when its asset is traded, when its time is over, or for the
    /// operator at any time.
    function test_commandWithoutAnOrderIsDoneWhenItsAssetIsTraded() public {
        _unbalanced();
        uint256 id = _align();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.finishCommand(id);
        vm.prank(operator);
        vault.swapForCommand(id, GAP, 0);
        vault.finishCommand(id);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
    }

    function test_commandWithoutAnOrderIsDoneAtItsDeadline() public {
        _unbalanced();
        uint256 id = _align();
        vm.warp(vault.command(id).deadline - 1);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.finishCommand(id);
        vm.warp(vault.command(id).deadline);
        vault.finishCommand(id);
    }

    function test_operatorFinishesACommandWithoutAnOrderAtOnce() public {
        _unbalanced();
        uint256 id = _align();
        vm.prank(operator);
        vault.finishCommand(id);
        assertEq(vault.openCommands().length, 0);
    }

    function test_nothingFinishesInAWindDown() public {
        _move(1985);
        uint256 id = _adjust();
        _fill(id, 0, 0, true);
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.finishCommand(id);
    }

    // ---------------------------------------------------------------- costs

    /// @dev What the short costs against Chainlink joins the cost of the asset, and the index falls.
    function test_costOfTheShortCountsInTheIndex() public {
        _move(1985);
        uint256 id = _adjust();
        Command memory c = vault.command(id);
        vm.prank(operator);
        vault.swapForCommand(id, c.assetLimit, 0);
        int256 swapCost = vault.command(id).cost;
        assertGt(swapCost, 0);

        // Bought back 5 USD above the price of Chainlink.
        _fill(id, c.size, Math.mulDiv(c.size, 1985e8, scale) + 5e6, true);
        int256 cost = vault.command(id).cost;
        assertEq(cost, swapCost + 5e6);

        int256 index = vault.fundingIndex();
        vm.expectEmit(address(vault));
        emit IVaultEvents.CostCharged(id, uint256(cost), 0);
        vault.finishCommand(id);
        assertLt(vault.fundingIndex(), index);
    }

    /// @dev A gain on one side is taken off the cost of the other, and only a cost is charged.
    function test_gainOfTheShortLowersTheCost() public {
        _move(1985);
        uint256 id = _adjust();
        Command memory c = vault.command(id);
        vm.prank(operator);
        vault.swapForCommand(id, c.assetLimit, 0);
        int256 swapCost = vault.command(id).cost;
        _fill(id, c.size, Math.mulDiv(c.size, 1985e8, scale) - 1e6, true);
        assertEq(vault.command(id).cost, swapCost - 1e6);
    }

    function test_costOfAResetIsNotCharged() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        Command memory c = vault.command(id);
        vm.prank(operator);
        vault.swapForCommand(id, c.assetLimit, 0);
        _fill(id, c.size, Math.mulDiv(c.size, 1760e8, scale) + 50e6, true);
        assertEq(vault.command(id).cost, 0);
        int256 index = vault.fundingIndex();
        vault.finishCommand(id);
        assertEq(vault.fundingIndex(), index, "it lowers the value of the vault only");
    }

    // ---------------------------------------------------------------- reset

    function test_resetNeedsTheBaseStatusNormalAndNoSeries() public {
        vault.setBaseStatus(Status.NoShort);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.prepareReset();
        vault.setBaseStatus(Status.Normal);

        series.open();
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.SeriesActive.selector);
        vault.prepareReset();
        series.settle();
        _prepare();
    }

    function test_resetIsNotForARound() public {
        _begin(1000e6, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RoundOpen.selector, HOUR));
        vault.prepareReset();
    }

    function test_resetNeedsPreparing() public {
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.startReset();
    }

    function test_resetIsStoppedByAPause() public {
        vm.prank(guardian);
        control.pause();
        vm.prank(operator);
        vm.expectRevert();
        vault.prepareReset();
        vm.prank(operator);
        vm.expectRevert();
        vault.startReset();
    }

    function test_prepareMovesTheBoxIntoTheCapital() public {
        Book memory b = _book();
        b.boxCash = 20e6;
        b.boxReceivable = 30e6;
        vault.setBook(b);
        _move(1760);
        int256 nav = vault.nav();
        _prepare();
        Book memory after_ = _book();
        assertEq(after_.boxCash, 0);
        assertEq(after_.boxReceivable, 0);
        assertEq(after_.capitalCash, 20e6);
        assertEq(after_.collateral, b.collateral + 30e6);
        assertEq(vault.nav(), nav, "the value of the vault stays");
    }

    /// @dev Price up: the short and the asset are cut down to 2/3 of the value, and nothing is bought.
    function test_resetThatOnlySells() public {
        _move(1760);
        assertEq(_prepare(), 0, "nothing is missing");
        uint256 id = _reset();
        Command memory c = vault.command(id);
        uint256 target = PositionMath.targetShort(vault.nav(), 1760e8, scale, lot);
        assertEq(uint256(c.kind), uint256(CommandKind.Reset));
        assertFalse(c.opensShort);
        assertTrue(c.sellsAsset);
        assertEq(c.size, _book().shortSize - target);
        assertEq(c.assetLimit, _book().asset - target);

        _complete(id);
        vault.finishCommand(id);
        Book memory b = _book();
        assertEq(b.shortSize, target);
        assertApproxEqAbs(b.asset, target, lot);
        assertTrue(vault.readyForSeries());
    }

    /// @dev Price down: the box and the capital that Lighter returns buy the missing asset.
    function test_resetBuysWhatItLacks() public {
        Book memory b = _book();
        b.boxCash = 20e6;
        b.boxReceivable = 30e6;
        vault.setBook(b);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + 20e6);
        _move(1440);

        uint256 ticketId = _prepare();
        WithdrawalTicket memory t = vault.ticket(ticketId);
        assertEq(uint256(t.purpose), uint256(WithdrawalPurpose.Capital));
        assertGt(t.amount, 600e6);
        assertEq(_prepare(), 0, "what was asked is not asked twice");
        assertEq(vault.tickets(), ticketId);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CapitalMissing.selector, t.amount));
        vault.startReset();

        // Lighter pays.
        usdg.mint(address(vault), t.amount);
        vault.collect();
        Book memory c0 = _book();
        assertEq(c0.capitalCash, 20e6 + t.amount);
        assertEq(c0.collateral, b.collateral + 30e6 - int256(t.amount));

        uint256 id = _reset();
        Command memory c = vault.command(id);
        assertTrue(c.opensShort);
        assertFalse(c.sellsAsset);
        _complete(id);
        vault.finishCommand(id);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
        assertTrue(vault.readyForSeries());
    }

    /// @dev Part of what Lighter owes arrives, and asking again asks for nothing more.
    function test_capitalThatArrivesInPartsIsNotAskedTwice() public {
        deal(address(usdg), address(vault), 0);
        _move(1440);
        uint256 ticketId = _prepare();
        uint256 asked = vault.ticket(ticketId).amount;
        usdg.mint(address(vault), asked / 2);
        vault.collect();
        assertEq(_prepare(), 0);
        assertEq(vault.tickets(), ticketId);
        usdg.mint(address(vault), asked - asked / 2);
        vault.collect();
        assertEq(_book().capitalCash, asked);
        assertGt(_reset(), 0);
    }

    /// @dev Money of the box that was asked for and has not arrived becomes money of the capital, and
    /// arrives as capital.
    function test_sweepThatIsOnItsWayBecomesCapital() public {
        // The money of the seed that no book counts would arrive as well.
        deal(address(usdg), address(vault), 0);
        Book memory b = _book();
        b.boxReceivable = 30e6;
        vault.setBook(b);
        vault.sweepFunding();
        // 10 of the 30 arrive as money of the box.
        usdg.mint(address(vault), 10e6);
        vault.collect();
        assertEq(_book().boxCash, 10e6);

        _move(1760);
        _prepare();
        Book memory after_ = _book();
        assertEq(after_.boxCash, 0);
        assertEq(after_.capitalCash, 10e6);
        assertEq(after_.collateral, b.collateral + 20e6);

        // The other 20 arrive as capital, not as box.
        usdg.mint(address(vault), 20e6);
        vault.collect();
        Book memory end = _book();
        assertEq(end.capitalCash, 30e6);
        assertEq(end.collateral, b.collateral);
        assertEq(end.boxCash, 0);
        assertEq(end.boxReceivable, 0);
    }

    function test_theMoneyForTheAssetStaysUntilTheResetEnds() public {
        _move(1440);
        Book memory b = _book();
        // The purchase of the reset at the worst price is kept.
        uint256 need = PositionMath.purchaseCost(
            PositionMath.targetShort(vault.nav(), 1440e8, scale, lot) - b.asset,
            1440e8,
            scale,
            terms.swapToleranceBps
        );
        _prepare();
        b.capitalCash = 800e6;
        vault.setBook(b);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + 800e6);
        assertEq(vault.depositCollateral(), 800e6 - need);
    }

    // ---------------------------------------------------------------- ready for a series

    function test_notReadyBeforeAReset() public view {
        assertFalse(vault.readyForSeries());
    }

    function test_aResetThatWasNotFilledCompletelyIsNotReady() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        Command memory c = vault.command(id);
        vm.prank(operator);
        vault.swapForCommand(id, c.assetLimit, 0);
        _fill(id, c.size - lot, Math.mulDiv(c.size - lot, 1760e8, scale), true);
        vault.finishCommand(id);
        assertFalse(vault.readyForSeries());
        // Reset again.
        _prepare();
        id = _reset();
        _complete(id);
        vault.finishCommand(id);
        assertTrue(vault.readyForSeries());
    }

    /// @dev The asset may be 5% from the price at 2x, and not a unit further, up or down. It is not a state
    /// that the vault keeps: the price coming back, or a new reset, opens it again.
    function test_readyOnlyWithin5PercentOfThePriceAt2x() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        _complete(id);
        vault.finishCommand(id);
        assertTrue(vault.readyForSeries());

        uint256 anchor = vault.referencePrice();
        uint256 limit = anchor * 500 / 10_000;
        uint256[4] memory prices =
            [anchor + limit, anchor + limit + 1, anchor - limit, anchor - limit - 1];
        bool[4] memory expected = [true, false, true, false];
        for (uint256 i; i < 4; ++i) {
            _moveExactly(prices[i]);
            assertEq(vault.readyForSeries(), expected[i], "limit");
        }
        _moveExactly(anchor);
        assertTrue(vault.readyForSeries(), "the price came back");
    }

    function test_notReadyWithoutAGoodPrice() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        _complete(id);
        vault.finishCommand(id);
        assertTrue(vault.readyForSeries());
        // Chainlink and the pool disagree.
        pool.setPrice(1800e8);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _setPrice(176_000);
        assertFalse(vault.readyForSeries());
    }

    function test_notReadyWithACommandOpen() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        _complete(id);
        vault.finishCommand(id);
        _unbalanced();
        _align();
        assertFalse(vault.readyForSeries());
    }

    function test_theNextSeriesNeedsANewReset() public {
        _move(1760);
        _prepare();
        uint256 id = _reset();
        _complete(id);
        vault.finishCommand(id);
        assertTrue(vault.readyForSeries());
        series.open();
        series.settle();
        vm.prank(address(series));
        vault.settleSeries(1, 0);
        assertFalse(vault.readyForSeries());
        _prepare();
    }

    /// @dev Price in 8 decimals, also where the pool cannot give it to the unit. The pool is near it.
    function _moveExactly(uint256 price) internal {
        pool.setPrice(price);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        feed.push(int256(price));
    }

    // ---------------------------------------------------------------- reopening

    function test_reopenIsForTheStatusWithoutAShort() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Normal));
        vault.startReopen();
    }

    function test_reopenNeedsTheReportOfThisHour() public {
        _withoutShort(7000e6);
        vm.warp(HOUR + 1 hours);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.ReportNotFresh.selector, HOUR));
        vault.startReopen();
    }

    function test_reopenIsNotForARound() public {
        _begin(1000e6, 0);
        _withoutShort(7000e6);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.RoundOpen.selector, HOUR));
        vault.startReopen();
    }

    /// @dev With the capital for the whole short, it opens 2/3 of the value, buying all of the asset.
    function test_reopenOpensTwoThirds() public {
        _withoutShort(7000e6);
        uint256 id = _reopen();
        Command memory c = vault.command(id);
        assertEq(uint256(c.kind), uint256(CommandKind.Reopen));
        assertTrue(c.opensShort);
        assertFalse(c.sellsAsset);
        assertEq(c.size, PositionMath.targetShort(10_000e6, 1600e8, scale, lot));
        assertEq(c.assetLimit, c.size);
    }

    /// @dev The money for the asset is kept, while the rest goes to Lighter, only for a Reopen.
    function test_reopenKeepsTheMoneyForTheAsset() public {
        _withoutShort(7000e6);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.depositCollateral();
        uint256 id = _reopen();
        uint256 kept = PositionMath.purchaseCost(
            vault.command(id).assetLimit, 1600e8, scale, terms.swapToleranceBps
        );
        assertEq(vault.depositCollateral(), 7000e6 - kept);
    }

    function test_reopenWithLessCapitalOpensLess() public {
        _withoutShort(3000e6);
        Command memory c = vault.command(_reopen());
        assertEq(c.size, PositionMath.reopenSize(_book(), 10_000e6, 1600e8, scale, lot, 150));
        assertLt(c.size, PositionMath.targetShort(10_000e6, 1600e8, scale, lot));
    }

    function test_reopenBringsTheVaultBackAndIsReady() public {
        _withoutShort(7000e6);
        uint256 id = _reopen();
        _complete(id);
        vault.depositCollateral();
        vault.finishCommand(id);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Normal));
        assertEq(vault.lostShortAt(), 0);
        assertEq(uint256(vault.status()), uint256(Status.Normal));
        assertTrue(vault.readyForSeries());
    }

    function test_aSmallerReopenIsNotReady() public {
        _withoutShort(3000e6);
        uint256 id = _reopen();
        _complete(id);
        vault.finishCommand(id);
        assertEq(uint256(vault.baseStatus()), uint256(Status.Normal));
        assertFalse(vault.readyForSeries());
    }

    /// @dev Asset without a short is sold after half an hour, so a Reopen comes before.
    function test_reopenWithAssetOnlyInTheFirstHalfHour() public {
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vault.judge();
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 30 minutes - 1);
        _setPrice(160_000);
        assertGt(_reopen(), 0);
    }

    function test_reopenWithAssetNotAfterHalfAnHour() public {
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vault.judge();
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        _setPrice(160_000);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.startReopen();
    }

    function test_reopenWithoutAssetAtAnyTime() public {
        _withoutShort(7000e6);
        vm.warp(HOUR + 40 minutes);
        _setPrice(160_000);
        assertGt(_reopen(), 0);
    }

    /// @dev An order that was not filled leaves the vault without a short, and the asset that was bought
    /// starts its half hour once.
    function test_reopenThatWasNotFilled() public {
        _withoutShort(7000e6);
        uint256 id = _reopen();
        Command memory c = vault.command(id);
        vm.prank(operator);
        vault.swapForCommand(id, Math.mulDiv(c.assetLimit, 1600e8, scale), 0);
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());

        uint64 first = vault.lostShortAt();
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        _setPrice(160_000);
        id = _reopen();
        _fill(id, 0, 0, true);
        vault.finishCommand(id);
        assertEq(vault.lostShortAt(), first, "not delayed by trying again");
    }
}
