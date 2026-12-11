// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {Book, Command, Fill, HoldReason, ReportKind, Status} from "../../src/types/GedhoTypes.sol";
import {ReferenceVault} from "../reference/ReferenceVault.sol";
import {Environment} from "./Environment.sol";

abstract contract PositionSetup is Environment {
    uint256 internal constant BPS = 1e14;

    function setUp() public virtual override {
        super.setUp();
        _hour(0);
        _assertStatus(Status.Normal);
    }

    function _assertPositionHeld() internal view {
        _assertHeld(HoldReason.POSITION);
        assertTrue(vault.outOfBalance());
        assertGt(vault.positionHeldSince(), 0);
    }
}

/// @notice 2x and the adjustment by the operator.
contract AdjustmentScenarioTest is PositionSetup {
    function test_normal() public view {
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, BPS);
        assertApproxEqAbs(vault.referencePrice(), uint256(START_PRICE) * 1e6, 0.5e8);
        assertFalse(vault.canAdjust());
        assertFalse(vault.canAlign());
        assertFalse(vault.canGuard(_round()));
        assertFalse(vault.canExitInEmergency());
        assertFalse(vault.canPublicAlign());
        assertFalse(vault.canReopen());
        assertEq(vault.sellableEth(), 0);
    }

    function test_priceDoesNotChangeTheValueWhenEthMatches() public {
        int256 before = vault.nav();
        _setEth(100_000);
        assertApproxEqAbs(vault.nav(), before, 1);
        _setEth(240_000);
        assertApproxEqAbs(vault.nav(), before, 1);
    }

    function test_beginsAt24Percent() public {
        uint32 price = _risen(terms.adjustRiseBps);
        _setEth(price - 1);
        assertFalse(vault.canAdjust());
        _refused();
        vault.startAdjustment();
        _setEth(price);
        assertTrue(vault.canAdjust());
        assertApproxEqAbs(vault.marginRatio(), 0.2097e18, 5 * BPS);
        assertFalse(vault.canGuard(_round()));
    }

    function test_fillsCompletely() public {
        (uint256 id, uint256 size) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _sell(id, size);
        _depositCollateral();
        lighter.processAll();
        _finish(id, lots, notional);
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 20 * BPS);
        assertApproxEqRel(vault.referencePrice(), vault.chainlink(), 0.001e18);
        assertFalse(vault.canAdjust());
        assertEq(_eth(), vault.book().shortSize);
        _assertStatus(Status.Normal);
        _checkCash();
    }

    /// @dev Money waiting in the vault counts like collateral.
    function test_moneyOnItsWayToLighterCounts() public {
        (uint256 id, uint256 size) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _sell(id, size);
        _finish(id, lots, notional);
        assertGt(vault.book().capitalCash, 0);
        assertLt(vault.marginRatio(), 0.3e18);
        assertApproxEqRel(vault.referencePrice(), vault.chainlink(), 0.001e18);
        assertLt(vault.reduction(), 0.01e18);
        assertFalse(vault.canAdjust());
    }

    /// @dev The reference moves by the part that was filled, so the triggers stay in front of the
    /// liquidation.
    function test_fillsInPart() public {
        uint256 before = vault.referencePrice();
        (uint256 id, uint256 size) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, size / 1e14 / 2);
        assertEq(lots, size / 1e14 / 2);
        _sell(id, lots * 1e14);
        _depositCollateral();
        assertEq(vault.book().capitalCash, 0, "a sale needs no money");
        lighter.processAll();
        _wait(P.COMMAND_LIFETIME);
        _finish(id, lots, notional);
        assertGt(vault.referencePrice(), before * 101 / 100);
        assertLt(vault.referencePrice(), vault.chainlink() * 99 / 100);
        assertGt(vault.reduction(), 0);
        _assertStatus(Status.Normal);
    }

    function test_isNotFilled() public {
        uint256 before = vault.referencePrice();
        (uint256 id,) = _adjustment();
        (uint256 lots,) = _trade(id, 0);
        assertEq(lots, 0);
        assertFalse(vault.canAdjust(), "one command at a time");
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        assertEq(vault.referencePrice(), before);
        assertTrue(vault.canAdjust(), "can be tried again");
        _assertStatus(Status.Normal);
    }

    /// @dev Reports settle a command, finishing it closes the books.
    function test_reportedIsNotFinished() public {
        (uint256 id, uint256 size) = _adjustment();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _refused();
        vault.finishCommand(id, true);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        assertTrue(vault.outOfBalance());
        _assertStatus(Status.Normal);
        _sell(id, size); // not too late
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
        _refused();
        vault.finishCommand(id, false);
    }

    /// @dev Trades for a command are not judged. A repair that is under way does not end the hold.
    function test_tradeForACommandDoesNotEndTheHold() public {
        _tooMuchEth(10_000);
        uint64 since = vault.positionHeldSince();
        uint256 id = vault.startAlign();
        _sell(id, 1e18);
        assertFalse(vault.outOfBalance());
        _assertHeld(HoldReason.POSITION);
        assertEq(vault.positionHeldSince(), since);
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
        assertEq(vault.positionHeldSince(), 0);
    }

    /// @dev 1.5% worse than Chainlink is the last price that counts, in both directions.
    function test_tradeForACommandHasAWorstPrice() public {
        (uint256 id,) = _adjustment();
        uint256 least = (0.5e18 * vault.chainlink() * 9850 + 1e24 - 1) / 1e24;
        vm.expectRevert(ReferenceVault.BadSwap.selector);
        vault.swapped(id, true, 0.5e18, least - 1);
        vault.swapped(id, true, 0.5e18, least);
    }

    function test_commandHasLimitedEth() public {
        (uint256 id, uint256 size) = _adjustment();
        weth.mint(address(this), 1e18);
        _refused();
        vault.swapped(id, true, size + 1, 1);
        _refused();
        vault.swapped(id, false, 1, 1);
    }

    function test_deadlineIsBeforeTheNextHour() public {
        _raiseEth(terms.adjustRiseBps);
        _wait(30 minutes);
        uint256 id = vault.startAdjustment();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp() + P.COMMAND_LIFETIME);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0); // minute 51
        id = vault.startAdjustment();
        assertEq(vault.command(id).deadline, vault.lastHour() + 1 hours - 1);
    }

    function test_noCommandShortlyBeforeTheHour() public {
        _raiseEth(terms.adjustRiseBps);
        _wait(55 minutes);
        assertTrue(vault.canAdjust());
        _wait(1);
        assertFalse(vault.canAdjust());
    }

    /// @dev After 30 minutes of a difference, the operator cannot stand in front of a repair.
    function test_needs36PercentWhileARepairIsDue() public {
        _tooMuchShort();
        _assertPositionHeld();
        _raiseEth(terms.adjustRiseBps);
        assertTrue(vault.canAdjust());
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        assertTrue(vault.repairIsDue());
        assertFalse(vault.canAdjust());
        assertFalse(vault.canAlign());
        _raiseEth(terms.guardRiseBps);
        assertTrue(vault.canAdjust());
    }
}

/// @notice ETH and short differ, and somebody removes the difference.
contract DifferenceScenarioTest is PositionSetup {
    function test_operatorSellsEth() public {
        _tooMuchEth(10_000);
        _assertPositionHeld();
        uint256 id = vault.startAlign();
        Command memory c = vault.command(id);
        assertEq(c.size, 0);
        assertEq(c.assetLimit, 1e18);
        assertEq(vault.sellableEth(), 0, "first the operator");
        _refused();
        vault.finishCommand(id, false);
        _sell(id, 1e18);
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
    }

    /// @dev A command without an order is not in the reports.
    function test_commandWithoutAnOrderEndsByItself() public {
        _tooMuchEth(10_000);
        uint256 id = vault.startAlign();
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
        _refused();
        vault.finishCommand(id, false);
        uint256 state = vm.snapshotState();
        vault.finishCommand(id, true);
        _assertPositionHeld();
        vm.revertToState(state);
        _wait(P.COMMAND_LIFETIME);
        vault.finishCommand(id, false);
        _assertPositionHeld();
        assertTrue(vault.canAlign());
    }

    function test_operatorClosesShort() public {
        uint256 size = _tooMuchShort();
        _assertPositionHeld();
        _depositCollateral();
        lighter.processAll();
        uint256 id = vault.startAlign();
        assertEq(vault.command(id).size, size);
        assertEq(vault.command(id).assetLimit, 0);
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        _assertStatus(Status.Normal);
        _checkCash();
    }

    /// @dev A short between two lots is closed up to the next lot.
    function test_differenceIsRoundedUpToALot() public {
        _raiseEth(terms.adjustRiseBps);
        _wait(10 minutes);
        uint256 id = vault.startAdjustment();
        _sell(id, 0.50001e18);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        id = vault.startAlign();
        assertEq(vault.command(id).size, 0.5001e18);
    }

    function test_smallDifferenceIsAllowed() public {
        uint256 tolerance = _eth() * P.POSITION_TOLERANCE_BPS / 10_000;
        assertGt(tolerance, terms.positionTolerance);
        lighter.deleverage(account, tolerance / 1e14, START_PRICE);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
        _assertStatus(Status.Normal);
        _refused();
        vault.startAlign();
        _tooMuchEth(1);
        _assertPositionHeld();
    }

    /// @dev Not judged while a command is open, judged when it ends.
    function test_differenceWaitsForOpenCommands() public {
        (uint256 id,) = _adjustment();
        lighter.deleverage(account, 10_000, lighter.markPrice());
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, 0, 0, false));
        assertTrue(vault.outOfBalance());
        _assertStatus(Status.Normal);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        _assertPositionHeld();
    }

    function test_holdKeepsItsStart() public {
        _tooMuchEth(10_000);
        uint64 since = vault.positionHeldSince();
        _wait(5 minutes);
        _accept(ReportKind.Execution, _fills());
        assertEq(vault.positionHeldSince(), since);
    }

    function test_anyoneSellsEthAfter30Minutes() public {
        _tooMuchEth(10_000);
        _wait(P.REPAIR_WINDOW - 1);
        assertEq(vault.sellableEth(), 0);
        _wait(1);
        assertEq(vault.sellableEth(), 1e18);
        _refused();
        vault.soldAfterTrigger(1e18 + 1, 1);
        _sellFree(0.4e18);
        _assertPositionHeld();
        _sellFree(0.6e18);
        _assertStatus(Status.Normal);
        assertEq(vault.sellableEth(), 0);
    }

    /// @dev An alignment of the operator keeps others out for 30 minutes, no longer.
    function test_alignmentOfTheOperatorIsNotAShield() public {
        _tooMuchEth(10_000);
        _wait(20 minutes);
        vault.startAlign();
        assertEq(vault.sellableEth(), 0);
        _wait(10 minutes);
        assertEq(vault.sellableEth(), 1e18);
    }

    function test_anyoneClosesShortAfter30Minutes() public {
        uint256 size = _tooMuchShort();
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW - 1);
        assertFalse(vault.canPublicAlign(), "first the operator");
        _wait(1);
        assertTrue(vault.canPublicAlign());
        uint256 id = vault.publicAlign();
        assertEq(vault.command(id).size, size);
        assertEq(vault.sellableEth(), 0);
        _refused();
        vault.publicAlign(); // one order at a time
        _send(id);
        assertEq(_finishContractOrder(id) * 1e14, size);
        _wait(10 minutes);
        _assertStatus(Status.Normal);
    }

    function test_publicOrderIsNotFilledAndRepeated() public {
        uint256 size = _tooMuchShort();
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        uint256 id = vault.publicAlign();
        _send(id);
        lighter.setLiquidity(0);
        assertEq(_finishContractOrder(id), 0);
        lighter.setLiquidity(ALL);
        assertTrue(vault.canPublicAlign());
        id = vault.publicAlign();
        _send(id);
        assertEq(_finishContractOrder(id) * 1e14, size);
        assertFalse(vault.outOfBalance());
    }

    /// @dev A public sale ends the alignment of the operator.
    function test_publicSaleEndsTheRepairOfTheOperator() public {
        _tooMuchEth(10_000);
        _wait(20 minutes);
        uint256 id = vault.startAlign();
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        _sellFree(1e18);
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
    }

    /// @dev An adjustment of the operator is ended like an alignment.
    function test_publicAlignEndsAnAdjustment() public {
        _tooMuchShort();
        _hour(0);
        _raiseEth(terms.adjustRiseBps);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW - 1);
        uint256 id = vault.startAdjustment();
        _wait(1);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.publicAlign(), 0);
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
    }

    /// @dev The same ETH as short, but the hold is not over yet.
    function test_nothingIsLeftToAlign() public {
        (uint256 id, uint256 size) = _adjustment();
        _sell(id, size / 2);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        _assertPositionHeld();
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        assertTrue(vault.canPublicAlign());
        _tooMuchEthFor(size / 2);
        assertEq(_eth(), vault.book().shortSize);
        assertFalse(vault.canPublicAlign());
        assertEq(vault.sellableEth(), 0);
    }

    /// @dev Lighter takes exactly the difference.
    function _tooMuchEthFor(uint256 eth) private {
        lighter.deleverage(account, eth / 1e14, lighter.markPrice());
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
    }

    function test_publicAlignDoesNotSellEth() public {
        _tooMuchEth(10_000);
        _wait(P.REPAIR_WINDOW);
        assertTrue(vault.repairIsDue());
        assertFalse(vault.canPublicAlign());
    }

    /// @dev The time since the forced closing is enough, also when the hold began later.
    function test_saleAfterAForcedClosingDuringACommand() public {
        (uint256 id,) = _adjustment();
        lighter.deleverage(account, 10_000, lighter.markPrice());
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, 0, 0, false));
        uint64 lost = vault.lostShortAt();
        vm.warp(vault.command(id).deadline);
        _finish(id, 0, 0);
        assertGt(vault.positionHeldSince(), lost);
        vm.warp(lost + P.REOPEN_WINDOW - 1);
        assertEq(vault.sellableEth(), 0);
        _wait(1);
        assertFalse(vault.repairIsDue());
        assertEq(vault.sellableEth(), 1e18);
    }

    /// @dev Less than 0.0001 ETH is left to sell.
    function test_commandWithoutAnOrderEndsWithDust() public {
        _tooMuchEth(10_000);
        uint256 id = vault.startAlign();
        _sell(id, 1e18 - market.shortLot());
        _refused();
        vault.finishCommand(id, false);
        _sell(id, 1e12);
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
    }

    /// @dev Exactly at its deadline.
    function test_commandWithoutAnOrderEndsAtItsDeadline() public {
        _tooMuchEth(10_000);
        uint256 id = vault.startAlign();
        vm.warp(vault.command(id).deadline - 1);
        _refused();
        vault.finishCommand(id, false);
        _wait(1);
        vault.finishCommand(id, false);
    }

    /// @dev The vault is so small that 0.005 ETH is the tolerance.
    function test_toleranceOfASmallVault() public {
        ReferenceVault fresh = _newReference();
        Book memory b;
        b.collateral = 1000e6;
        b.asset = 0.5e18;
        b.shortSize = 0.505e18;
        fresh.begin(b, SUPPLY);
        assertFalse(fresh.outOfBalance());
        b.shortSize = 0.5051e18;
        fresh.begin(b, SUPPLY);
        assertTrue(fresh.outOfBalance());
    }

    function test_oldPriceStopsTheRepairs() public {
        _tooMuchShort();
        uint256 state = vm.snapshotState();
        assertTrue(vault.canAlign());
        feed.push(0);
        assertFalse(vault.canAlign());
        assertFalse(vault.canAdjust());
        vm.revertToState(state);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        assertTrue(vault.canPublicAlign());
        _wait(26 hours);
        assertFalse(vault.canPublicAlign());
        _refused();
        vault.publicAlign();
    }

    /// @dev An open repair of the operator is ended first, so that its fill is not closed twice.
    function test_publicAlignEndsTheRepairOfTheOperator() public {
        _tooMuchShort();
        _refused();
        vault.publicAlign();
        // Started just before others may act.
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW - 1);
        uint256 id = vault.startAlign();
        _wait(1);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.publicAlign(), 0);
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.openCommands(), 1);
        (uint256 lots, uint256 notional) = _trade(id, 1000);
        _finish(id, lots, notional);
        uint256 next = vault.publicAlign();
        assertGt(next, id);
        assertEq(vault.command(next).size, vault.book().shortSize - _eth());
    }

    /// @dev Nobody sells ETH while the public order is open.
    function test_othersWaitForThePublicOrder() public {
        _tooMuchShort();
        _hour(0);
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        uint256 id = vault.publicAlign();
        _send(id);
        vault.closeAll();
        assertEq(vault.sellableEth(), 0);
    }

    function test_publicAlignDoesNotDisturbAGuard() public {
        _tooMuchShort();
        _silence();
        _raiseEth(terms.guardRiseBps);
        vault.guard(_round());
        _wait(P.REPAIR_WINDOW);
        assertTrue(vault.repairIsDue());
        _refused();
        vault.publicAlign();
    }
}

/// @notice guard() by anyone.
contract GuardScenarioTest is PositionSetup {
    function _guard() private returns (uint256 id, uint256 size) {
        _silence();
        _raiseEth(terms.guardRiseBps);
        id = vault.guard(_round());
        size = vault.command(id).size;
        _send(id);
        _wait(10 minutes); // until the average of the pool followed
    }

    function test_needsSilence() public {
        _silentHour();
        _silentHour();
        _raiseEth(terms.guardRiseBps);
        assertFalse(vault.canGuard(_round()), "exactly two hours");
        _wait(1);
        assertTrue(vault.canGuard(_round()));
        assertApproxEqAbs(vault.marginRatio(), 0.1029e18, 5 * BPS);
    }

    /// @dev Silence counts from the hour that was reported, not from the last report.
    function test_reportBetweenTheHoursDoesNotEndTheSilence() public {
        uint256 hour = vault.lastHour();
        _wait(59 minutes);
        _accept(ReportKind.Execution, _fills());
        vm.warp(hour + P.OPERATOR_SILENT_AFTER + 1);
        assertTrue(vault.operatorSilent());
    }

    function test_needs36Percent() public {
        _silence();
        uint32 price = _risen(terms.guardRiseBps);
        _setEth(price - 1);
        assertFalse(vault.canGuard(_round()));
        _refused();
        vault.guard(0);
        _setEth(price);
        assertTrue(vault.canGuard(_round()));
    }

    /// @dev Reports arrive, but nobody adjusts.
    function test_withoutSilence() public {
        _wait(5 minutes);
        _raiseEth(terms.adjustRiseBps);
        uint80 sustained = _round();
        _wait(20 minutes);
        _raiseEth(terms.guardRiseBps);
        uint80 recent = _round();
        assertFalse(vault.operatorSilent());
        _wait(10 minutes - 1);
        assertFalse(vault.canGuard(sustained), "29:59 is too short");
        _wait(1);
        assertTrue(vault.canGuard(sustained));
        assertFalse(vault.canGuard(recent), "was not in force 30 minutes ago");
        assertFalse(vault.canGuard(sustained - 1), "was over");
        _assertStatus(Status.Normal);
    }

    function test_withoutSilenceNeeds24PercentBefore() public {
        _wait(5 minutes);
        _setEth(_risen(terms.adjustRiseBps) - 1);
        uint80 sustained = _round();
        _wait(30 minutes);
        _raiseEth(terms.guardRiseBps);
        assertFalse(vault.canGuard(sustained));
    }

    function test_fillsCompletely() public {
        (uint256 id, uint256 size) = _guard();
        assertEq(vault.book().assetToSell, size);
        assertEq(vault.sellableEth(), size);
        uint256 least = vault.leastUsdg(size);
        vm.expectRevert(ReferenceVault.BadSwap.selector);
        vault.soldAfterTrigger(size, least - 1);
        uint256 state = vm.snapshotState();
        vault.soldAfterTrigger(size, least);
        vm.revertToState(state);
        _sellFree(size);
        assertEq(vault.command(id).assetTraded, size);
        assertEq(vault.sellableEth(), 0);
        _depositCollateral();
        assertFalse(vault.canGuard(_round()), "only once");
        assertTrue(vault.holdReasons() & HoldReason.GUARD != 0);
        _assertStatus(Status.Held);

        _catchUp();
        lighter.processAll();
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, _lastOrder().size, _lastOrder().notional, true));
        assertTrue(vault.holdReasons() & HoldReason.GUARD != 0, "until it is finished");
        vault.finishCommand(id, false);
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 20 * BPS);
        _wait(10 minutes);
        _assertStatus(Status.Normal);
        _checkCash();
        _refresh();
        assertFalse(vault.canGuard(_round()));
        _silence();
        _raiseEth(terms.guardRiseBps);
        assertTrue(vault.canGuard(_round()), "again after it was settled");
    }

    /// @dev The result of the order is unknown until it is reported. ETH is sold at once.
    function test_leavesADifferenceUntilReports() public {
        (, uint256 size) = _guard();
        _sellFree(size);
        assertEq(_position(), vault.book().shortSize, "only queued");
        assertTrue(vault.outOfBalance());
        lighter.processAll();
        assertEq(_position(), _eth(), "closed at Lighter");
        assertTrue(vault.outOfBalance(), "not in the books yet");
        assertTrue(vault.holdReasons() & HoldReason.POSITION == 0);
    }

    function test_isNotFilled() public {
        (uint256 id, uint256 size) = _guard();
        _sellFree(size);
        _catchUp();
        lighter.setLiquidity(0);
        assertEq(_finishContractOrder(id), 0);
        lighter.setLiquidity(ALL);
        _wait(10 minutes);
        _assertPositionHeld();
        assertEq(vault.book().shortSize - _eth(), size);
        assertFalse(vault.canPublicAlign(), "first the operator");
        vm.warp(vault.positionHeldSince() + P.REPAIR_WINDOW);
        id = vault.publicAlign();
        assertEq(vault.command(id).size, size);
    }

    function test_fillsInPart() public {
        (uint256 id, uint256 size) = _guard();
        _sellFree(size);
        _catchUp();
        lighter.setLiquidity(5000);
        assertEq(_finishContractOrder(id), 5000);
        _wait(10 minutes);
        _assertPositionHeld();
        assertEq(vault.book().shortSize - _eth(), size - 0.5e18);
    }

    /// @dev Up to 5% above Chainlink it fills, above that it does not.
    function test_orderHasAWorstPrice() public {
        (, uint256 size) = _guard();
        uint32 worst = _worstPrice();
        assertApproxEqAbs(worst, uint256(lighter.markPrice()) * 105 / 100, 1);
        uint256 state = vm.snapshotState();
        lighter.setBookPrice(worst + 1);
        lighter.processAll();
        assertEq(_lastOrder().size, 0);
        vm.revertToState(state);
        lighter.setBookPrice(worst);
        lighter.processAll();
        assertEq(_lastOrder().size, size / 1e14);
    }

    /// @dev Guard goes on without the sale. Anyone can sell the rest at once when it works again.
    function test_ethCannotBeSold() public {
        (, uint256 size) = _guard();
        pool.setFailing(true);
        vm.expectRevert("failing");
        this.sellFree(size);
        pool.setFailing(false);
        _sellFree(size / 2);
        assertEq(vault.sellableEth(), size - size / 2);
        _sellFree(size - size / 2);
        _refused();
        vault.soldAfterTrigger(1, 1);
    }

    function sellFree(uint256 eth) external {
        _sellFree(eth);
    }

    /// @dev What was not sold when guard ends becomes a difference.
    function test_ethIsNotSoldBeforeGuardEnds() public {
        (uint256 id, uint256 size) = _guard();
        _catchUp();
        _finishContractOrder(id);
        assertEq(vault.book().assetToSell, 0);
        assertEq(vault.sellableEth(), 0);
        assertEq(_eth() - vault.book().shortSize, size);
        _wait(P.REPAIR_WINDOW);
        _assertPositionHeld();
        _sellFree(size);
        _assertStatus(Status.Normal);
    }

    /// @dev The average of the pool is behind after a jump. That holds the vault, not the guard.
    function test_poolIsBehind() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        assertFalse(vault.priceIsGood());
        assertTrue(vault.holdReasons() & HoldReason.PRICE != 0);
        assertTrue(vault.canGuard(_round()));
        vault.guard(_round());
        uint256 eth = vault.sellableEth();
        assertGt(eth, 0);
        vm.expectRevert(ReferenceVault.PriceDeviates.selector);
        vault.soldAfterTrigger(eth, type(uint256).max);
        _wait(10 minutes);
        _sellFree(eth);
    }

    /// @dev A shallow pool gives less than 1.5% below Chainlink. The sale waits for a better price.
    function test_badPriceOfThePoolIsRefused() public {
        (, uint256 size) = _guard();
        pool.setLiquidity(1e14);
        vm.expectRevert("Too little received");
        this.sellFree(size);
        uint256 least = vault.leastUsdg(size);
        assertApproxEqRel(
            least, size * vault.chainlink() / market.valueScale() * 985 / 1000, 0.0001e18
        );
        vm.expectRevert(ReferenceVault.BadSwap.selector);
        vault.soldAfterTrigger(size, least - 1);
        pool.setLiquidity(1e18);
        _sellFree(size);
    }

    /// @dev The vault has less ETH than the part of the short that must be closed.
    function test_lessEthThanTheReduction() public {
        ReferenceVault fresh = _newReference();
        Book memory b = vault.book();
        b.asset = 0.1e18;
        fresh.begin(b, SUPPLY);
        vm.warp(vm.getBlockTimestamp() + P.OPERATOR_SILENT_AFTER + 1);
        _setEth(uint32(uint256(START_PRICE) * 137 / 100));
        uint256 id = fresh.guard(0);
        assertGt(fresh.command(id).size, 0.1e18);
        assertEq(fresh.command(id).assetLimit, 0.1e18);
        assertEq(fresh.sellableEth(), 0.1e18);
    }

    /// @dev ETH that an earlier adjustment still sells is not sold again by everybody.
    function test_everySaleCounts() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 id = vault.startAdjustment();
        vault.guard(0);
        _wait(10 minutes);
        uint256 left = vault.sellableEth();
        _sell(id, 0.1e18);
        assertEq(vault.sellableEth(), left - 0.1e18);
    }

    function test_endsCommandsOfTheOperator() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 id = vault.startAdjustment();
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        _wait(1 minutes);
        vault.guard(_round());
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        assertEq(vault.openCommands(), 2);
    }
}

/// @notice emergencyExit() by anyone.
contract EmergencyExitScenarioTest is PositionSetup {
    function _exit() private returns (uint256 id) {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        id = vault.emergencyExit();
        _send(id);
        _wait(10 minutes);
    }

    function test_needs48PercentAndSilence() public {
        _raiseEth(terms.emergencyRiseBps);
        assertFalse(vault.canExitInEmergency(), "reports arrive");
        _refused();
        vault.emergencyExit();
        _silence();
        assertTrue(vault.canExitInEmergency());
        assertApproxEqAbs(vault.marginRatio(), 0.0135e18, 5 * BPS);
        assertFalse(lighter.liquidatable(account), "just before the liquidation");
        _setEth(_risen(terms.emergencyRiseBps) - 1);
        assertFalse(vault.canExitInEmergency());
        assertTrue(vault.canGuard(_round()));
    }

    function test_closesEverything() public {
        uint256 id = _exit();
        assertFalse(vault.canExitInEmergency(), "only once");
        assertFalse(vault.canGuard(_round()));
        assertEq(vault.sellableEth(), _eth());
        _sellFree(_eth());
        (uint256 capital,) = vault.depositable();
        assertEq(capital, 0, "money stays in the vault");
        _catchUp();
        _finishContractOrder(id);
        assertEq(_position(), 0);
        _wait(10 minutes);
        _assertStatus(Status.NoShort);
        assertApproxEqRel(uint256(vault.nav()), CAPITAL, 0.002e18);
        assertEq(vault.lostShortAt(), 0, "no ETH");
        assertTrue(vault.canReopen());
    }

    /// @dev The short is gone, but the ETH is not sold yet.
    function test_ethIsLeftWhenItEnds() public {
        uint256 id = _exit();
        _catchUp();
        _finishContractOrder(id);
        _assertBase(Status.NoShort);
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        assertEq(vault.sellableEth(), 0, "first the operator");
        _wait(P.REOPEN_WINDOW);
        _sellFree(_eth());
    }

    /// @dev The order of a guard that was replaced ends later, and changes nothing.
    function test_replacedGuardEndsWithoutEffect() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 first = vault.guard(0);
        _setEth(_risen(terms.emergencyRiseBps));
        uint256 id = vault.emergencyExit();
        _catchUp();
        _wait(1 minutes);
        Fill[] memory fills = new Fill[](2);
        fills[0] = _fill(first, 0, 0, true)[0];
        fills[1] = _fill(id, 0, 0, false)[0];
        _accept(ReportKind.Execution, fills);
        vault.finishCommand(first, false);
        assertTrue(vault.holdReasons() & HoldReason.EMERGENCY_EXIT != 0);
        assertGt(vault.sellableEth(), 0);
    }

    function test_isNotFilled() public {
        uint256 id = _exit();
        _sellFree(_eth());
        _catchUp();
        lighter.setLiquidity(0);
        _finishContractOrder(id);
        lighter.setLiquidity(ALL);
        _wait(10 minutes);
        _assertBase(Status.Normal);
        _assertPositionHeld();
    }

    function test_afterGuard() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 first = vault.guard(_round());
        _setEth(_risen(terms.emergencyRiseBps));
        assertFalse(vault.canGuard(_round()));
        assertTrue(vault.canExitInEmergency());
        uint256 id = vault.emergencyExit();
        assertEq(
            vault.holdReasons() & (HoldReason.GUARD | HoldReason.EMERGENCY_EXIT),
            HoldReason.EMERGENCY_EXIT
        );
        assertEq(vault.book().assetToSell, 0);
        assertEq(vault.openCommands(), 2, "the first stays open");
        assertGt(id, first);
    }

    /// @dev The short was lost between the trigger and the order.
    function test_afterALiquidation() public {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        uint32 price = _risen(5000);
        lighter.setPrice(price);
        assertTrue(lighter.liquidatable(account));
        lighter.liquidate(account, _position() / 1e14, price);
        uint256 id = vault.emergencyExit();
        _send(id);
        lighter.processAll();
        assertFalse(_lastOrder().accepted, "nothing to close");
        _setEth(price);
        _wait(10 minutes);
        _sellFree(_eth());
        _catchUp();
        _finish(id, 0, 0);
        _assertBase(Status.NoShort);
        assertEq(_eth(), 0);
    }

    /// @dev An order of the operator that waits at Lighter is cancelled first.
    function test_waitingOrdersAreCancelled() public {
        lighter.placeOrder(account, true, 1000, 500_000);
        _exit();
        lighter.processAll();
        assertEq(lighter.restingOrders(account), 0);
        assertEq(_position(), 0);
    }

    function test_endsCommandsOfTheOperator() public {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        uint256 id = vault.startAdjustment();
        _wait(1 minutes);
        vault.emergencyExit();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
    }
}

/// @notice Lighter takes the short, and the vault opens it again or sells the ETH.
contract LostShortScenarioTest is PositionSetup {
    function test_isLostWhenBothReportsSayIt() public {
        int256 before = vault.nav();
        uint32 price = _raiseEth(4900);
        lighter.liquidate(account, _position() / 1e14, price + 1000);
        assertEq(_position(), 0);
        assertGt(vault.book().shortSize, 0, "not reported yet");
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        assertEq(vault.book().shortSize, 0);
        _assertStatus(Status.NoShort);
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        // 10 USD for each ETH worse than the price.
        assertApproxEqAbs(before - vault.nav(), int256(_eth() * 10 / 1e12), 1);
        _checkCash();
        assertFalse(vault.canAdjust());
        assertFalse(vault.canAlign());
        assertFalse(vault.canGuard(_round()));
        assertFalse(vault.canExitInEmergency());
    }

    function _reopen() private returns (uint256 id) {
        id = vault.startReopen();
        Command memory c = vault.command(id);
        assertTrue(c.opensShort);
        if (c.sellsAsset) _sell(id, c.assetLimit);
        else _buy(id);
        _depositCollateral();
        lighter.processAll();
    }

    /// @dev A third of the ETH becomes collateral, and the position is at 2x again.
    function test_isOpenedAgain() public {
        _loseShort();
        assertEq(vault.sellableEth(), 0, "first the operator");
        uint256 eth = _eth();
        uint256 id = _reopen();
        assertApproxEqAbs(vault.command(id).size, eth * 2 / 3, 1e15);
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        _assertStatus(Status.Normal);
        assertEq(vault.lostShortAt(), 0);
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 20 * BPS);
        assertTrue(vault.readyForSeries());
        _checkCash();
    }

    /// @dev Only an opening may send money to Lighter.
    function test_moneyStaysWithoutAShort() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        assertGt(vault.book().capitalCash, 1000e6);
        assertEq(vault.depositedCollateral(), 0);
    }

    /// @dev The money for ETH that is still to buy stays in the vault, also when the price is old.
    function test_purchaseHasAWorstPrice() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        uint256 id = vault.startReopen();
        uint256 least = (1000e6 * uint256(1e24) + vault.chainlink() * 10_150 - 1)
            / (vault.chainlink() * 10_150);
        vm.expectRevert(ReferenceVault.BadSwap.selector);
        vault.swapped(id, false, least - 1, 1000e6);
        vault.swapped(id, false, least, 1000e6);
    }

    /// @dev Exactly 0.0001 ETH is still ETH without a short.
    function test_smallestEthThatEndsTheTimeToOpen() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW + 1);
        _sellFree(_eth() - market.shortLot());
        assertEq(_eth(), market.shortLot());
        assertFalse(vault.canReopen());
        _sellFree(1e12);
        assertTrue(vault.canReopen());
    }

    function test_moneyToBuyEthStays() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        uint256 id = vault.startReopen();
        uint256 eth = vault.command(id).assetLimit;
        uint256 reserve = (eth * vault.chainlink() * 10_150 + 1e24 - 1) / 1e24;
        (uint256 capital,) = vault.depositable();
        assertEq(capital, vault.book().capitalCash - reserve);
        _wait(26 hours);
        (uint256 later,) = vault.depositable();
        assertEq(later, capital);
    }

    /// @dev Closing the books needs no price.
    function test_openingEndsWithAnOldPrice() public {
        _loseShort();
        uint256 id = _reopen();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        feed.push(0);
        uint256 state = vm.snapshotState();
        _wait(26 hours);
        vault.finishCommand(id, false);
        _assertBase(Status.Normal);
        vm.revertToState(state);
        vault.finishCommand(id, false);
        _assertBase(Status.Normal);
    }

    /// @dev What 2x needed when it began counts.
    function test_priceMovesWhileItIsOpened() public {
        _loseShort();
        uint256 id = _reopen();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _setEth(uint32(vault.chainlink() / 1e6 * 98 / 100));
        Fill[] memory fills = _fill(id, lots, notional, true);
        --fills[0].priceRoundId;
        _wait(1 minutes);
        _accept(ReportKind.Execution, fills);
        vault.finishCommand(id, false);
        assertFalse(vault.readyForSeries(), "no good price");
        _wait(10 minutes);
        assertTrue(vault.readyForSeries());
    }

    /// @dev The ETH was not traded, so the position is not at 2x.
    function test_openingWithoutItsEthIsNotReady() public {
        _loseShort();
        usdg.mint(address(this), 5000e6);
        lighter.gift(account, 5000e6); // Lighter wants collateral first
        uint256 id = vault.startReopen();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        assertGt(lots, 0);
        _finish(id, lots, notional);
        _assertBase(Status.Normal);
        assertTrue(vault.outOfBalance());
        assertFalse(vault.readyForSeries());
    }

    function test_openingDuringASeriesIsNotReady() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        vault.openSeries();
        _loseShort();
        uint256 id = _reopen();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        _assertStatus(Status.Normal);
        assertFalse(vault.readyForSeries());
        _refused();
        vault.openSeries();
    }

    function test_othersWaitWhileItIsOpened() public {
        _loseShort();
        _wait(20 minutes);
        uint256 id = vault.startReopen();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        assertEq(vault.sellableEth(), 0);
        vm.warp(vault.command(id).deadline);
        _finish(id, 0, 0);
        assertEq(vault.sellableEth(), _eth());
    }

    function test_isNotOpenedInTime() public {
        _loseShort();
        uint64 lost = vault.lostShortAt();
        uint256 id = vault.startReopen();
        (uint256 lots,) = _trade(id, 0);
        assertEq(lots, 0);
        assertFalse(vault.canReopen(), "one command at a time");
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        assertEq(vault.lostShortAt(), lost, "failing does not give more time");
        _assertStatus(Status.NoShort);
        vm.warp(lost + P.REOPEN_WINDOW);
        assertTrue(vault.canReopen());
        assertEq(vault.sellableEth(), _eth());
        _wait(1);
        assertFalse(vault.canReopen());
        _sellFree(_eth());
        assertEq(vault.lostShortAt(), 0);
        assertTrue(vault.canReopen(), "with new ETH");
    }

    /// @dev Half of the order fills. The operator has 30 minutes for the other half of the ETH.
    function test_isOpenedInPart() public {
        _loseShort();
        _wait(20 minutes);
        uint256 id = _reopen();
        (uint256 lots, uint256 notional) = _trade(id, vault.command(id).size / 2e14);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, lots, notional);
        _assertBase(Status.Normal);
        _assertPositionHeld();
        assertEq(vault.lostShortAt(), 0);
        assertEq(vault.sellableEth(), 0);
        assertFalse(vault.readyForSeries());
        _wait(P.REPAIR_WINDOW);
        assertEq(vault.sellableEth(), _eth() - vault.book().shortSize);
    }

    /// @dev New ETH was bought for an opening that failed. Anyone sells it after 30 minutes.
    function test_boughtEthIsSoldAfterAFailedOpening() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        assertEq(vault.lostShortAt(), 0);
        _hour(0);
        uint256 id = vault.startReopen();
        _buy(id);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        assertEq(vault.sellableEth(), 0);
        _wait(P.REOPEN_WINDOW);
        assertEq(vault.sellableEth(), _eth());
        assertGt(_eth(), 1e18);
    }

    /// @dev No more than the ETH that the money in the vault can buy.
    function test_openingIsLimitedByTheMoneyInTheVault() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        uint256 money = vault.book().capitalCash;
        assertLt(vault.reopenSize() * vault.chainlink() / market.valueScale() * 1015 / 1000, money);
        uint256 id = vault.startReopen();
        _buy(id);
        _depositCollateral();
        lighter.processAll();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        _assertBase(Status.Normal);
        assertFalse(vault.outOfBalance());
        _checkCash();
    }

    /// @dev ETH fell, so most of the money is at Lighter and the position stays below 2x.
    function test_openingWithMoneyAtLighterIsNotComplete() public {
        _setEth(130_000);
        lighter.deleverage(account, _position() / 1e14, 130_000);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        _assertStatus(Status.NoShort);
        assertEq(vault.reopenSize(), _eth());
        uint256 id = vault.startReopen();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        _assertStatus(Status.Normal);
        assertGt(vault.marginRatio(), 0.8e18);
        assertFalse(vault.readyForSeries(), "needs a reset");
    }

    /// @dev The price may be 1.5% worse, and the money must still be enough.
    /// @dev What a finished command did not buy is free again.
    function test_finishedPurchaseKeepsNoMoney() public {
        _loseShort();
        vm.warp(vault.lostShortAt() + P.REOPEN_WINDOW);
        _sellFree(_eth());
        uint256 id = vault.startReopen();
        usdg.mint(address(this), 5000e6);
        lighter.gift(account, 5000e6);
        (uint256 lots, uint256 notional) = _trade(id, 10_000);
        vm.warp(vault.command(id).deadline);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        vault.finishCommand(id, false);
        _assertBase(Status.Normal);
        assertGt(vault.command(id).assetLimit - vault.command(id).assetTraded, 1e18);
        (uint256 capital,) = vault.depositable();
        assertEq(capital, vault.book().capitalCash);
    }

    function test_openingLeavesRoomForABadPrice() public {
        ReferenceVault fresh = _newReference();
        fresh.seed(20e6, 6e6, 20e18);
        assertEq(fresh.reopenSize(), 0.0082e18, "limited by the value");
        fresh = _newReference();
        fresh.seed(20e6, 8e6, 20e18);
        // 12 USDG buy 0.00729 ETH at the worst price, 0.0074 at the price.
        assertEq(fresh.reopenSize(), 0.0072e18);
    }

    function test_partOfItIsLost() public {
        uint32 price = _raiseEth(5000);
        lighter.liquidate(account, 10_000, price);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        assertEq(_eth() - vault.book().shortSize, 1e18);
        _assertPositionHeld();
        uint256 id = vault.startAlign();
        _sell(id, 1e18);
        vault.finishCommand(id, true);
        _assertStatus(Status.Normal);
        assertEq(vault.lostShortAt(), 0);
    }

    /// @dev The time begins again with every forced closing.
    function test_secondLossStartsTheTimeAgain() public {
        _tooMuchEth(10_000);
        uint64 first = vault.lostShortAt();
        _wait(20 minutes);
        _tooMuchEth(1000);
        assertGt(vault.lostShortAt(), first);
        assertEq(vault.positionHeldSince(), first);
    }

    /// @dev Lighter takes part of a healthy short at a fair price.
    function test_deleveraging() public {
        int256 before = vault.nav();
        _tooMuchEth(10_000);
        assertEq(vault.nav(), before);
        _assertPositionHeld();
        _wait(P.REOPEN_WINDOW);
        assertEq(vault.sellableEth(), 1e18);
    }

    /// @dev A jump so large that the account is worth nothing. The vault loses the collateral only.
    function test_lossIsNeverMoreThanTheCollateral() public {
        uint32 price = _raiseEth(9000);
        lighter.liquidate(account, _position() / 1e14, price);
        assertEq(lighter.value(account), 0);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        assertEq(vault.equity(), 0);
        _assertStatus(Status.NoShort);
        _checkCash();
    }
}

/// @notice Old or bad prices, and the end of Lighter.
contract PositionPriceScenarioTest is PositionSetup {
    /// @dev 25 hours and one second without a round of Chainlink.
    function test_oldPriceStopsTheTriggers() public {
        _raiseEth(terms.emergencyRiseBps);
        _wait(25 hours);
        assertTrue(vault.canGuard(_round()));
        assertTrue(vault.canExitInEmergency());
        _wait(1);
        assertFalse(vault.canGuard(_round()));
        assertFalse(vault.canExitInEmergency());
        assertTrue(vault.holdReasons() & HoldReason.PRICE != 0);
    }

    function test_orderPriceWithAnOldChainlink() public {
        uint256 price = uint256(START_PRICE) * 1e6;
        assertEq(vault.worstOrderPrice(), price * 105 / 100);
        _wait(26 hours);
        assertEq(vault.worstOrderPrice(), price * 2);
        lighter.setPrice(START_PRICE * 14 / 10);
        _send(vault.closeAll());
        lighter.processAll();
        assertEq(_position(), 0);
    }

    /// @dev Twice the last price that was a price.
    function test_orderPriceWithABadChainlink() public {
        uint256 price = uint256(START_PRICE) * 1e6;
        int256 value = vault.nav();
        feed.push(0);
        assertEq(vault.worstOrderPrice(), price * 2);
        feed.push(-1);
        assertEq(vault.worstOrderPrice(), price * 2);
        assertEq(vault.nav(), value);
    }

    function test_badChainlinkStopsGuardAndEmergencyExit() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 state = vm.snapshotState();
        feed.setBroken(true);
        assertFalse(vault.canGuard(0));
        vm.revertToState(state);
        feed.push(0);
        assertFalse(vault.canGuard(0));
        feed.push(-1);
        assertFalse(vault.canGuard(0));
    }

    /// @dev Nothing can be sent to Lighter any more, so no command begins.
    function test_noCommandAfterLighterStopped() public {
        _tooMuchShort();
        _raiseEth(terms.emergencyRiseBps);
        _wait(P.REPAIR_WINDOW);
        uint256 stopAt = vm.getBlockTimestamp() + 14 days;
        lighter.cancelAllOrders(account);
        vm.warp(stopAt);
        _refresh();
        assertTrue(vault.canGuard(0));
        assertTrue(vault.canExitInEmergency());
        assertTrue(vault.canAdjust());
        assertTrue(vault.canPublicAlign());
        lighter.activateDesertMode();
        assertFalse(vault.canGuard(0));
        assertFalse(vault.canExitInEmergency());
        assertFalse(vault.canAdjust());
        assertFalse(vault.canPublicAlign());
        assertTrue(vault.canWindDown());
    }

    /// @dev The window of 30 minutes is open.
    function test_noReopeningAfterLighterStopped() public {
        _loseShort();
        assertTrue(vault.canReopen());
        _stopAtOnce();
        assertFalse(vault.canReopen());
        _refused();
        vault.startReopen();
    }

    function test_nothingBeginsAfterLighterStopped() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        assertTrue(vault.readyForSeries());
        vault.prepareReset();
        _stopAtOnce();
        _refused();
        vault.openSeries();
        _refused();
        vault.prepareReset();
        _refused();
        vault.startReset();
        _refused();
        vault.closeAll();
    }

    /// @dev Lighter takes no money any more, in a wind-down neither.
    function test_noMoneyIsSentAfterTheEnd() public {
        (uint256 id, uint256 size) = _adjustment();
        _sell(id, size);
        (uint256 capital,) = vault.depositable();
        assertEq(capital, vault.book().capitalCash);
        assertGt(capital, 1000e6);
        uint256 state = vm.snapshotState();
        _stopAtOnce();
        (capital,) = vault.depositable();
        assertEq(capital, 0);
        vm.clearMockedCalls();
        vm.revertToState(state);
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        (capital,) = vault.depositable();
        assertEq(capital, 0);
    }

    function test_closeIsNotRepeatedAfterLighterStopped() public {
        uint256 id = vault.closeAll();
        _send(id);
        lighter.setLiquidity(0);
        _finishContractOrder(id);
        uint256 state = vm.snapshotState();
        vault.repeatClose();
        vm.revertToState(state);
        _stopAtOnce();
        _refused();
        vault.repeatClose();
    }

    /// @dev Lighter stops now. How that happens is shown elsewhere.
    function _stopAtOnce() private {
        vm.mockCall(address(lighter), abi.encodeWithSignature("desertMode()"), abi.encode(true));
    }
}

/// @notice Back to 2x between two series.
contract ResetScenarioTest is PositionSetup {
    /// @dev ETH fell, so the short is below 2x. Money comes from Lighter to buy ETH.
    function test_afterAFall() public {
        uint256 eth = _eth();
        _hour(int256(1e20) / int256(eth) * 0.5e6); // half a dollar in the box
        assertGt(vault.book().boxReceivable, 0);
        _setEth(130_000);
        assertGt(vault.marginRatio(), 0.8e18);
        _wait(10 minutes);

        int256 total = vault.nav();
        uint256 missing = vault.prepareReset();
        assertEq(vault.book().boxReceivable, 0, "the box is capital now");
        assertEq(vault.nav(), total);
        uint256 target = uint256(total) * 2 / 3 / 130_000 * 1e14;
        assertEq(
            missing, ((target - eth) * 1300 * (10_000 + terms.swapToleranceBps) + 1e16 - 1) / 1e16
        );

        vm.expectRevert(abi.encodeWithSelector(ReferenceVault.CapitalMissing.selector, missing));
        vault.startReset();
        _withdraw(missing);
        vault.receivedCapital(missing);
        (uint256 capital,) = vault.depositable();
        assertEq(capital, 0, "kept for the reset");

        uint256 id = vault.startReset();
        assertEq(vault.command(id).size, target - vault.book().shortSize);
        _buy(id);
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        assertApproxEqRel(vault.referencePrice(), 1300e8, 0.002e18);
        assertApproxEqRel(vault.nav(), total, 0.0005e18);
        _depositCollateral();
        lighter.processAll();
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 20 * BPS);
        assertTrue(vault.readyForSeries());
        _assertStatus(Status.Normal);
        _checkCash();
    }

    /// @dev ETH rose, but not by 24%.
    function test_afterARise() public {
        _setEth(190_000);
        _wait(10 minutes);
        assertEq(vault.prepareReset(), 0);
        uint256 id = vault.startReset();
        assertFalse(vault.command(id).opensShort);
        _sell(id, vault.command(id).assetLimit);
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _depositCollateral();
        lighter.processAll();
        _finish(id, lots, notional);
        assertApproxEqAbs(vault.marginRatio(), 0.5e18, 20 * BPS);
        assertTrue(vault.readyForSeries());
    }

    function test_fillsInPart() public {
        _setEth(190_000);
        _wait(10 minutes);
        vault.prepareReset();
        uint256 id = vault.startReset();
        (uint256 lots, uint256 notional) = _trade(id, 1000);
        _sell(id, 0.1e18);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, lots, notional);
        assertFalse(vault.readyForSeries());
        _refused();
        vault.openSeries();
        _refused();
        vault.startReset(); // prepare again
        vault.prepareReset();
        assertGt(vault.startReset(), id);
    }

    /// @dev Less than a lot is missing, so the command has no size and ends at once.
    function test_nothingToDo() public {
        vault.prepareReset();
        uint256 id = vault.startReset();
        assertEq(vault.command(id).size, 0);
        vault.finishCommand(id, false);
        assertTrue(vault.readyForSeries());
        uint256 state = vm.snapshotState();
        vault.closeAll();
        assertFalse(vault.readyForSeries());
        vm.revertToState(state);
        vault.openSeries();
    }

    function test_notDuringASeries() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        vault.openSeries();
        _refused();
        vault.prepareReset();
        _refused();
        vault.startReset();
        vault.settleSeries();
        assertFalse(vault.readyForSeries(), "needs a new reset");
        vault.prepareReset();
    }

    function test_notWhileHeld() public {
        _tooMuchEth(10_000);
        _refused();
        vault.prepareReset();
    }

    function test_notWhileACommandIsOpen() public {
        (uint256 id,) = _adjustment();
        _refused();
        vault.prepareReset();
        _refused();
        vault.startReset();
        assertEq(vault.openCommands(), id);
    }

    /// @dev Money kept for the reset is free again when a series opens or the status changes.
    function test_moneyKeptForTheResetIsReleased() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        _setEth(130_000);
        _wait(10 minutes);
        uint256 missing = vault.prepareReset();
        _withdraw(missing);
        vault.receivedCapital(missing);
        (uint256 capital,) = vault.depositable();
        assertEq(capital, 0);
        uint256 state = vm.snapshotState();
        _setEth(160_000);
        _wait(10 minutes);
        vault.openSeries();
        (capital,) = vault.depositable();
        assertEq(capital, missing);
        vm.revertToState(state);
        // The same after an emergency and the way back from it.
        uint256 id = vault.closeAll();
        _send(id);
        _finishContractOrder(id);
        _sellFree(_eth());
        _assertBase(Status.NoShort);
        id = vault.startReopen();
        uint256 reserve = vault.command(id).assetLimit * 1300 * 1015 / 1e15;
        (capital,) = vault.depositable();
        assertApproxEqAbs(capital, vault.book().capitalCash - reserve, 1e6);
    }

    /// @dev A series does not open far from 2x, and opens again when ETH comes back or after a reset.
    function test_farFromTheResetIsNotReady() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        uint256 reference_ = vault.referencePrice();
        uint32 lowest = uint32((reference_ * 95 + 1e8 - 1) / 1e8);
        uint32 highest = uint32(reference_ * 105 / 1e8);
        uint32[4] memory prices = [lowest, highest, lowest - 1, highest + 1];
        for (uint256 i; i < prices.length; ++i) {
            _setEth(prices[i]);
            assertFalse(vault.readyForSeries(), "no good price");
            _wait(10 minutes);
            assertEq(vault.readyForSeries(), i < 2);
        }
        _refused();
        vault.openSeries();

        vault.prepareReset();
        uint256 id = vault.startReset();
        _sell(id, vault.command(id).assetLimit);
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        assertTrue(vault.readyForSeries());
    }

    /// @dev Filled completely, but the ETH does not match.
    function test_withoutItsEthIsNotReady() public {
        _setEth(190_000);
        _wait(10 minutes);
        vault.prepareReset();
        uint256 id = vault.startReset();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _finish(id, lots, notional);
        assertTrue(vault.outOfBalance());
        assertFalse(vault.readyForSeries());
    }

    /// @dev Not while a command is open, and not in an emergency.
    function test_readinessNeedsAQuietVault() public {
        vault.prepareReset();
        uint256 id = vault.startReset();
        uint256 state = vm.snapshotState();
        vault.closeAll();
        vault.finishCommand(id, false);
        assertFalse(vault.readyForSeries(), "emergency");
        vm.revertToState(state);
        vault.finishCommand(id, false);
        assertTrue(vault.readyForSeries());
        vault.prepareReset();
        vault.startReset();
        assertFalse(vault.readyForSeries(), "open command");
        _refused();
        vault.openSeries();
    }

    function test_noSeriesWhileHeld() public {
        vault.prepareReset();
        vault.finishCommand(vault.startReset(), false);
        _tooMuchEth(10_000);
        _refused();
        vault.openSeries();
    }

    /// @dev The part of the box that is already in the vault becomes capital, too.
    function test_moneyOfTheBoxBecomesCapital() public {
        _hour(int256(1e20) / int256(_eth()) * 0.6e6);
        _hour(int256(1e20) / int256(_eth()) * 0.6e6);
        uint256 amount = uint256(vault.book().boxReceivable);
        _withdraw(amount);
        vault.receivedFunding(amount);
        int256 total = vault.nav();
        vault.prepareReset();
        assertEq(vault.book().boxCash, 0);
        assertEq(vault.book().capitalCash, amount);
        assertEq(vault.nav(), total);
    }

    function test_notShortlyBeforeTheHour() public {
        vault.prepareReset();
        vm.warp(vault.lastHour() + 55 minutes + 1);
        _refused();
        vault.startReset();
        vm.warp(vault.lastHour() + 55 minutes);
        vault.startReset();
    }

    function test_needsPreparation() public {
        _refused();
        vault.startReset();
    }
}

/// @notice The first money and the first position.
contract OpeningScenarioTest is Environment {
    function _start() internal override {
        usdg.mint(address(this), terms.seedDeposit - terms.seedCollateral);
        _createAccount(terms.seedCollateral);
        vault.seed(terms.seedDeposit, terms.seedCollateral, 20e18);
    }

    function test_beginsWithoutAShort() public {
        ReferenceVault fresh = _newReference();
        assertEq(uint8(fresh.baseStatus()), uint8(Status.NoShort));
        _assertStatus(Status.NoShort);
        assertEq(vault.sharePrice(), 1e18);
        assertEq(vault.referencePrice(), 0);
        assertEq(vault.lostShortAt(), 0);
        assertTrue(vault.canReopen());
    }

    /// @dev Before the first money there is nothing to report and nothing to end.
    function test_nothingIsLateBeforeTheFirstMoney() public {
        ReferenceVault fresh = _newReference();
        assertEq(uint8(fresh.status()), uint8(Status.NoShort));
        assertEq(fresh.holdReasons(), 0);
        assertFalse(fresh.canWindDown());
    }

    /// @dev Nothing to close, but the command still waits for both reports.
    function test_closingNothingWaitsForReports() public {
        uint256 id = vault.closeAll();
        assertEq(vault.command(id).size, 0);
        _refused();
        vault.finishCommand(id, true);
        _finish(id, 0, 0);
        _assertStatus(Status.NoShort);
    }

    function test_firstPosition() public {
        uint256 id = vault.startReopen();
        uint256 size = vault.command(id).size;
        assertEq(size, terms.seedDeposit * 2 / 3 / START_PRICE * 1e14);
        _buy(id);
        assertEq(vault.depositedCollateral(), 0, "less than Lighter takes");
        (uint256 lots, uint256 notional) = _trade(id, type(uint256).max);
        assertEq(lots, size / 1e14);
        _finish(id, lots, notional);
        _assertStatus(Status.Normal);
        assertGt(vault.marginRatio(), 0.4e18);
        assertTrue(vault.readyForSeries());
        _checkMoney();
    }

    /// @dev Exactly one dollar is taken.
    function test_smallestDeposit() public {
        for (uint256 i; i < 2; ++i) {
            ReferenceVault fresh = _newReference();
            Book memory b;
            b.capitalCash = 1e6 - i;
            fresh.begin(b, 20e18);
            assertEq(fresh.depositedCollateral(), i == 0 ? 1e6 : 0);
        }
    }

    function test_firstPositionIsTriedAgain() public {
        uint256 id = vault.startReopen();
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        _assertStatus(Status.NoShort);
        assertEq(vault.lostShortAt(), 0);
        assertTrue(vault.canReopen());
    }

    /// @dev Reports are expected from the first hour, also without a short.
    function test_reportsWithoutAShort() public {
        _hour(0.01e8);
        assertEq(vault.fundingIndex(), 0);
        _wait(71 minutes);
        _assertHeld(HoldReason.REPORT_LATE);
        assertFalse(vault.canReopen());
    }

    function test_emergencyWithoutAShort() public {
        vault.closeAll();
        _assertStatus(Status.Emergency);
    }
}
