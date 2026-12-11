// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {HoldReason, Report, ReportKind, Status} from "../../src/types/GedhoTypes.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {ReferenceVault} from "../reference/ReferenceVault.sol";
import {Environment} from "./Environment.sol";

/// @notice Every status and every reason of a hold can be reached and left.
contract StatusScenarioTest is Environment {
    function setUp() public override {
        super.setUp();
        _hour(0);
    }

    // ---------------------------------------------------------------- held

    function test_normal() public view {
        _assertStatus(Status.Normal);
        assertEq(vault.holdReasons(), 0);
    }

    function test_heldByALateReport() public {
        _silentHour();
        _wait(10 minutes);
        _assertStatus(Status.Normal);
        _wait(1);
        _assertHeld(HoldReason.REPORT_LATE);
        _catchUp();
        _assertStatus(Status.Normal);
    }

    function test_heldByDifferentReports() public {
        MockReporter.Distortion memory d;
        d.cash = 1e6;
        operator.distort(d);
        _nextHour(0);
        _report(ReportKind.Hourly, _fills());
        _assertHeld(HoldReason.REPORT_MISMATCH);
        operator.distort(_honest());
        _accept(ReportKind.Hourly, _fills());
        _assertStatus(Status.Normal);
    }

    function test_heldByALimit() public {
        MockReporter.Distortion memory d;
        d.cash = 1000e6;
        operator.distort(d);
        second.distort(d);
        _nextHour(0);
        _report(ReportKind.Hourly, _fills());
        _assertHeld(HoldReason.REPORT_LIMIT);
        operator.distort(_honest());
        second.distort(_honest());
        _accept(ReportKind.Hourly, _fills());
        _assertStatus(Status.Normal);
    }

    function test_heldByADifference() public {
        _tooMuchEth(10_000);
        _assertHeld(HoldReason.POSITION);
        uint256 id = vault.startAlign();
        _sell(id, 1e18);
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
    }

    function test_heldByGuard() public {
        _silence();
        _raiseEth(terms.guardRiseBps);
        uint256 id = vault.guard(0);
        _send(id);
        _wait(10 minutes);
        _sellFree(vault.sellableEth());
        _catchUp();
        _assertHeld(HoldReason.GUARD);
        _finishContractOrder(id);
        _assertStatus(Status.Normal);
    }

    function test_heldByTheEmergencyExit() public {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        uint256 id = vault.emergencyExit();
        _send(id);
        _wait(10 minutes);
        _sellFree(vault.sellableEth());
        _catchUp();
        _assertHeld(HoldReason.EMERGENCY_EXIT);
        _finishContractOrder(id);
        _assertStatus(Status.NoShort);
    }

    function test_heldByAnOldPrice() public {
        for (uint256 i; i < 24; ++i) {
            _hour(0);
        }
        _assertStatus(Status.Normal);
        _wait(1);
        _assertHeld(HoldReason.PRICE);
        _refresh();
        _assertStatus(Status.Normal);
    }

    function test_heldByABadPrice() public {
        feed.push(0);
        _assertHeld(HoldReason.PRICE);
        feed.push(-1);
        _assertHeld(HoldReason.PRICE);
        feed.setBroken(true);
        _assertHeld(HoldReason.PRICE);
    }

    /// @dev Chainlink moved, the average of the pool did not.
    function test_heldWhileChainlinkAndThePoolDisagree() public {
        feed.push(int256(uint256(START_PRICE)) * 1e6 * 1009 / 1000);
        _assertStatus(Status.Normal);
        feed.push(int256(uint256(START_PRICE)) * 1e6 * 1011 / 1000);
        _assertHeld(HoldReason.PRICE);
        pool.setPrice(uint256(START_PRICE) * 1e6 * 1011 / 1000);
        _assertHeld(HoldReason.PRICE);
        _wait(10 minutes);
        _assertStatus(Status.Normal);
    }

    /// @dev One swap changes the price of the pool, and the average only after a while.
    function test_manipulatedPoolHoldsTheVaultSlowly() public {
        weth.mint(address(this), 10e18);
        pool.setLiquidity(1e15);
        _sellOutside(10e18);
        assertLt(pool.price(), 1400e8);
        _assertStatus(Status.Normal);
        _wait(5 minutes);
        _assertHeld(HoldReason.PRICE);
    }

    function test_severalReasonsTogether() public {
        _tooMuchEth(10_000);
        _wait(71 minutes);
        feed.push(0);
        _assertHeld(HoldReason.POSITION | HoldReason.REPORT_LATE | HoldReason.PRICE);
    }

    // ---------------------------------------------------------------- emergency

    /// @dev Only Admin starts it. Anyone repeats an order that did not fill.
    function test_emergency() public {
        uint256 id = vault.closeAll();
        _send(id);
        _assertStatus(Status.Emergency);
        assertEq(vault.sellableEth(), vault.book().asset);
        _refused();
        vault.repeatClose(); // the first is open

        lighter.setLiquidity(20_000);
        assertEq(_finishContractOrder(id), 20_000);
        lighter.setLiquidity(ALL);
        _assertStatus(Status.Emergency);

        id = vault.repeatClose();
        _send(id);
        assertEq(_finishContractOrder(id) * 1e14, vault.command(id).size);
        assertEq(vault.book().shortSize, 0);
        _assertStatus(Status.Emergency);
        _refused();
        vault.repeatClose(); // nothing left

        _sellFree(vault.book().asset / 2);
        _assertStatus(Status.Emergency);
        _sellFree(vault.book().asset);
        _assertStatus(Status.NoShort);
    }

    function test_emergencyCanBeStartedAgain() public {
        vault.closeAll();
        assertGt(vault.closeAll(), 1);
        _assertStatus(Status.Emergency);
    }

    /// @dev A report that shows a short does not end it.
    function test_exceptionalReportDoesNotEndAnEmergency() public {
        vault.closeAll();
        MockReporter.Distortion memory d;
        d.cash = 1000e6;
        operator.distort(d);
        second.distort(d);
        _wait(1 minutes);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fill(1, 0, 0, false));
        vault.receiveReports(a, b);
        vault.approveExceptional(0);
        vm.warp(vault.exceptionalReadyAt());
        _refresh();
        vault.executeExceptional(a);
        assertGt(vault.book().shortSize, 0);
        _assertStatus(Status.Emergency);
    }

    function test_nothingIsSentToLighterInAnEmergency() public {
        _send(vault.closeAll());
        _sellFree(vault.book().asset);
        assertGt(vault.book().capitalCash, 0);
        assertEq(vault.depositedCollateral(), 0);
    }

    function test_emergencyStopsTheOperatorAndTheTriggers() public {
        _raiseEth(terms.emergencyRiseBps);
        _finishContractOrder(_sent(vault.closeAll(), 0));
        _silence();
        assertFalse(vault.canAdjust());
        assertFalse(vault.canAlign());
        assertFalse(vault.canGuard(0));
        assertFalse(vault.canExitInEmergency());
        assertFalse(vault.canPublicAlign());
        assertFalse(vault.canReopen());
    }

    /// @dev Sends an order that will fill only `fillable`.
    function _sent(uint256 id, uint256 fillable) private returns (uint256) {
        _send(id);
        lighter.setLiquidity(fillable);
        return id;
    }

    function test_emergencyReplacesGuard() public {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        vault.guard(0);
        vault.closeAll();
        assertEq(vault.holdReasons() & HoldReason.GUARD, 0);
        _assertStatus(Status.Emergency);
    }

    function test_emergencyReplacesTheEmergencyExit() public {
        _silence();
        _raiseEth(terms.emergencyRiseBps);
        vault.emergencyExit();
        vault.closeAll();
        assertEq(vault.holdReasons() & HoldReason.EMERGENCY_EXIT, 0);
        _assertStatus(Status.Emergency);
    }

    function test_emergencyEndsCommandsOfTheOperator() public {
        _raiseEth(terms.adjustRiseBps);
        uint256 id = vault.startAdjustment();
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        _wait(1 minutes);
        vault.closeAll();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
    }

    function test_emergencyEndsADifference() public {
        _tooMuchEth(10_000);
        vault.closeAll();
        assertEq(vault.holdReasons(), 0);
        assertEq(vault.positionHeldSince(), 0);
    }

    // ---------------------------------------------------------------- no short

    function test_noShortAndBack() public {
        uint32 price = _raiseEth(5000);
        lighter.liquidate(account, _position() / 1e14, price);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        _assertStatus(Status.NoShort);
        uint256 id = vault.startReopen();
        _sell(id, vault.command(id).assetLimit);
        _depositCollateral();
        lighter.processAll();
        (uint256 lots, uint256 notional) = _trade(id, ALL);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        _assertStatus(Status.NoShort);
        vault.finishCommand(id, false);
        _assertStatus(Status.Normal);
    }

    /// @dev The short is gone, but a command is open. The status waits for it.
    function test_noShortWaitsForOpenCommands() public {
        _raiseEth(terms.adjustRiseBps);
        _wait(10 minutes);
        uint256 id = vault.startAdjustment();
        uint32 price = _raiseEth(5000);
        lighter.liquidate(account, _position() / 1e14, price);
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, 0, 0, false));
        assertEq(vault.book().shortSize, 0);
        _assertBase(Status.Normal);
        uint256 state = vm.snapshotState();
        _wait(P.OPERATOR_SILENT_AFTER);
        assertTrue(vault.operatorSilent());
        assertFalse(vault.canGuard(0), "nothing to close");
        assertFalse(vault.canExitInEmergency());
        vm.revertToState(state);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
        _assertBase(Status.NoShort);
    }

    function test_noShortBecomesAnEmergency() public {
        test_emergency();
        vault.closeAll();
        _assertStatus(Status.Emergency);
    }

    function test_noShortHasNoFunding() public {
        test_emergency();
        _nextHour(0.01e8);
        assertEq(lighter.fundingAt(account, vm.getBlockTimestamp()), 0);
        _accept(ReportKind.Hourly, _fills());
        assertEq(vault.fundingIndex(), 0);
    }

    function test_heldWithoutAShort() public {
        test_emergency();
        _wait(71 minutes);
        _assertHeld(HoldReason.REPORT_LATE);
        assertEq(uint8(vault.baseStatus()), uint8(Status.NoShort));
        assertFalse(vault.canReopen());
    }

    // ---------------------------------------------------------------- wind-down

    function test_windDownAfter14DaysWithoutReports() public {
        _wait(59 minutes);
        _accept(ReportKind.Execution, _fills()); // not a report of an hour
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER);
        assertFalse(vault.canWindDown());
        _refused();
        vault.startWindDown();
        _wait(1);
        vault.startWindDown();
        _assertStatus(Status.WindDown);
    }

    function test_windDownAfterLighterStopped() public {
        _assertStatus(Status.Normal);
        usdg.mint(makeAddr("gedho.anyone"), 1e6);
        vm.startPrank(makeAddr("gedho.anyone"));
        usdg.approve(address(lighter), 1e6);
        // Never processed.
        lighter.deposit(makeAddr("gedho.anyone"), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 1e6);
        vm.stopPrank();
        for (uint256 i; i < 14 * 24; ++i) {
            if (i % 24 == 0) _refresh();
            assertFalse(lighter.activateDesertMode());
            _hour(0);
        }
        _assertStatus(Status.Normal);
        assertFalse(vault.canWindDown());
        assertTrue(lighter.activateDesertMode());
        assertTrue(vault.canWindDown());
        vault.startWindDown();
        _assertStatus(Status.WindDown);

        uint256 worth = lighter.exitValue(account);
        lighter.performDesert(account, address(this), P.LIGHTER_ASSET_USDG, uint128(worth), "");
        uint256 before = usdg.balanceOf(address(this));
        lighter.withdrawPendingBalance(address(this), P.LIGHTER_ASSET_USDG, uint128(worth));
        assertEq(usdg.balanceOf(address(this)) - before, worth);
    }

    function test_windDownFromAnEmergency() public {
        vault.closeAll();
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        _assertStatus(Status.WindDown);
    }

    /// @dev Nothing of the other rules works any more.
    function test_windDownIsForever() public {
        _tooMuchEth(10_000);
        uint256 id = vault.startAlign();
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        _refresh();
        _setEth(260_000);
        Report memory r;
        vm.expectRevert(abi.encodeWithSelector(ReferenceVault.BadReport.selector, "wind-down"));
        vault.receiveReports(r, r);
        _refused();
        vault.closeAll();
        _refused();
        vault.startWindDown();
        _refused();
        vault.repeatClose();
        _refused();
        vault.prepareReset();
        _refused();
        vault.swapped(id, true, 1, 1);
        _refused();
        vault.finishCommand(id, true);
        _refused();
        vault.executeExceptional(r);
        assertEq(vault.positionHeldSince(), 0);
        assertEq(vault.holdReasons() & HoldReason.POSITION, 0);
        assertEq(vault.sellableEth(), 0);
        assertEq(vault.depositedCollateral(), 0);
        assertFalse(vault.canAdjust());
        assertFalse(vault.canAlign());
        assertFalse(vault.canGuard(0));
        assertFalse(vault.canExitInEmergency());
        assertFalse(vault.canPublicAlign());
        assertFalse(vault.canReopen());
        _assertStatus(Status.WindDown);
    }

    /// @dev An approved report does not count any more.
    function test_windDownEndsExceptionalReports() public {
        MockReporter.Distortion memory d;
        d.cash = 1000e6;
        operator.distort(d);
        second.distort(d);
        _wait(1 minutes);
        (Report memory a, Report memory b) = _read(ReportKind.Execution, _fills());
        vault.receiveReports(a, b);
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER - 1 hours);
        vault.approveExceptional(0);
        vm.warp(vault.exceptionalReadyAt());
        _refresh();
        uint256 state = vm.snapshotState();
        vault.executeExceptional(a);
        vm.revertToState(state);
        vault.startWindDown();
        _refused();
        vault.executeExceptional(a);
    }

    function test_windDownWithoutAShort() public {
        _loseShort();
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        _assertStatus(Status.WindDown);
    }

    function test_strongestStatusIsShown() public {
        _tooMuchEth(10_000);
        _assertStatus(Status.Held);
        _send(vault.closeAll());
        feed.push(0);
        assertGt(vault.holdReasons(), 0);
        _assertStatus(Status.Emergency);
        vm.warp(vault.lastHour() + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        _assertStatus(Status.WindDown);
    }

    /// @dev Somebody else sells ETH in the pool.
    function _sellOutside(uint256 eth) private {
        address anyone = makeAddr("gedho.anyone");
        weth.transfer(anyone, eth);
        vm.startPrank(anyone);
        weth.approve(address(router), eth);
        router.exactInputSingle(
            MockSwapRouter.ExactInputSingleParams(
                address(weth), address(usdg), pool.fee(), anyone, eth, 0, 0
            )
        );
        vm.stopPrank();
    }
}
