// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {Batch, Book, ExitRequest, Round, Status} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice FV waits in the queue, a round closes its part, and anyone claims the USDG for its owner.
contract QueueExitTest is QueueSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    address internal holder = makeAddr("gedho.holder");
    address internal stranger2 = makeAddr("gedho.claimer");

    /// @dev The collateral that the books of the vault count is really at Lighter.
    function setUp() public override {
        super.setUp();
        uint256 collateral = uint256(vault.book().collateral);
        usdg.mint(address(this), collateral);
        usdg.approve(address(lighter), collateral);
        lighter.deposit(address(vault), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, collateral);
        lighter.processAll();
    }

    function _exit(address owner, uint256 shares) internal returns (uint256) {
        _give(owner, shares);
        return _requestExit(owner, shares);
    }

    function _give(address owner, uint256 shares) internal {
        vm.prank(holder);
        vault.transfer(owner, shares);
    }

    function _requestExit(address owner, uint256 shares) internal returns (uint256) {
        vm.startPrank(owner);
        vault.approve(address(q), shares);
        uint256 id = q.requestExit(shares, owner);
        vm.stopPrank();
        return id;
    }

    /// @dev The round of the next hour takes the exits, closes `lots` of them, and is final.
    function _finalExitRound(uint256 lots) internal returns (Round memory) {
        _closeNextRound();
        _closeExit(lots, PRICE, PRICE);
        q.finalizeRound();
        return q.round(uint64(block.timestamp - 10 minutes));
    }

    /// @dev Everything that is still at Lighter arrives.
    function _arrive() internal {
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        vault.collect();
    }

    // ---------------------------------------------------------------- requests

    function test_requestLocksTheShares() public {
        _give(alice, 1000e18);
        vm.prank(alice);
        vault.approve(address(q), 1000e18);
        vm.expectEmit(address(q));
        emit IGedhoQueue.ExitRequested(1, alice, 1, 1000e18);
        vm.prank(alice);
        uint256 id = q.requestExit(1000e18, alice);

        assertEq(vault.balanceOf(address(q)), 1000e18);
        assertEq(vault.balanceOf(alice), 0);
        ExitRequest memory r = q.exitRequest(id);
        assertEq(r.owner, alice);
        assertEq(r.batch, 1);
        assertEq(r.shares, 1000e18);
        assertEq(q.batch(1).shares, 1000e18);
        (,, uint256 newExit,) = q.liveBatches();
        assertEq(newExit, 1);
    }

    function test_badRequests() public {
        vm.expectRevert(IGedhoQueue.ZeroAmount.selector);
        q.requestExit(0, alice);
        vm.expectRevert(IGedhoQueue.NoOwner.selector);
        q.requestExit(1e18, address(0));
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.StatusForbids.selector, Status.WindDown));
        q.requestExit(1e18, alice);
    }

    function test_requestInEveryOtherStatus() public {
        vault.setHeld(true);
        _exit(alice, 1e18);
        vault.setHeld(false);
        vault.setBaseStatus(Status.NoShort);
        _exit(alice, 1e18);
        vault.setBaseStatus(Status.Emergency);
        _exit(alice, 1e18);
        assertEq(q.batch(1).shares, 3e18);
    }

    function test_cancel() public {
        _exit(alice, 1000e18);
        _exit(bob, 500e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NotOwner.selector, 1));
        q.cancelExit(1);

        vm.expectEmit(address(q));
        emit IGedhoQueue.ExitCancelled(1, alice, 1000e18);
        vm.prank(alice);
        q.cancelExit(1);

        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(q.batch(1).shares, 500e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.cancelExit(1);
    }

    function test_noCancelAfterTheRoundTookIt() public {
        _exit(alice, 1000e18);
        _closeNextRound();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestTaken.selector, 1));
        q.cancelExit(1);
    }

    // ---------------------------------------------------------------- rounds

    function test_closeTakesTheWaitingExits() public {
        _exit(alice, 1000e18);
        _exit(bob, 500e18);
        uint256 supply = vault.effectiveSupply();

        _nextHour();
        vm.expectEmit(address(q));
        emit IGedhoQueue.BatchTaken(1, NEXT);
        q.closeRound();

        Round memory r = q.round(NEXT);
        assertEq(r.exitBatch, 1);
        assertEq(r.exitCommandId, vault.exitCommand());
        assertEq(r.exitShares, 1500e18);
        assertEq(r.entryBatch, 0);
        assertEq(q.batch(1).roundHour, NEXT);
        assertEq(vault.effectiveSupply(), supply - 1500e18);
    }

    /// @dev Below one lot of the short the exit waits, and may be cancelled.
    function test_tinyExitWaits() public {
        _exit(alice, Math.mulDiv(lot, vault.effectiveSupply(), vault.book().shortSize) - 1);
        _nextHour();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        assertEq(q.batch(1).roundHour, 0);
        vm.prank(alice);
        q.cancelExit(1);
    }

    /// @dev Without a short the exit only sells its asset.
    function test_exitWithoutAShort() public {
        _exit(alice, 1000e18);
        vault.closeShort(vault.book().shortSize, uint256(vault.book().shortNotional));
        vault.setBaseStatus(Status.NoShort);
        _closeNextRound();
        _sellExit(_leaving().asset, PRICE);
        q.finalizeRound();
        _arrive();
        assertApproxEqRel(q.claimExit(1), 1000e6, 0.001e18);
    }

    /// @dev Everything but the seed leaves, and an entry comes in the same round.
    function test_allLeaveTogether() public {
        uint256 all = vault.balanceOf(holder);
        uint256 seed = vault.totalSupply() - all;
        _exit(alice, all / 3);
        _exit(bob, all - all / 3);
        _request(stranger, 1000e6, 0);
        uint256 price = vault.sharePrice();

        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        _closeExit(type(uint256).max, PRICE, PRICE);
        q.finalizeRound();
        _arrive();

        uint256 paidAlice = q.claimExit(1);
        uint256 paidBob = q.claimExit(2);
        Round memory r = q.round(NEXT);
        assertEq(r.exitSharesReturned, 0);
        assertLe(paidAlice + paidBob, r.exitUsdg, "I11");
        assertApproxEqAbs(paidAlice + paidBob, r.exitUsdg, 1);
        assertApproxEqRel(paidAlice, (all / 3) * price / 1e30, 0.001e18);
        assertApproxEqRel(paidBob, (all - all / 3) * price / 1e30, 0.001e18);
        assertEq(usdg.balanceOf(alice), paidAlice);
        assertEq(usdg.balanceOf(bob), paidBob);
        assertEq(vault.balanceOf(address(q)), r.sharesMinted, "only the new shares are left");
        assertEq(vault.totalSupply(), seed + r.sharesMinted);
        assertGe(vault.sharePrice(), price, "I3");
    }

    /// @dev The entry joins first, then the part of the exit that was not closed joins the larger vault.
    function test_entryAndPartOfAnExitInOneRound() public {
        _exit(alice, 2000e18);
        _request(bob, 3000e6, 0);
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();
        Book memory v = vault.book();
        int256 box = int256(v.boxCash) + v.boxReceivable;

        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        _closeExit(vault.command(vault.exitCommand()).size / lot / 3, PRICE, PRICE);
        q.finalizeRound();
        Round memory r = q.round(NEXT);

        assertGt(r.sharesMinted, 0);
        assertGt(r.exitSharesReturned, 0);
        int256 navAfter = vault.nav();
        uint256 supplyAfter = vault.effectiveSupply();
        assertGe(navAfter * int256(supply), nav * int256(supplyAfter), "I3");
        v = vault.book();
        int256 boxAfter = int256(v.boxCash) + v.boxReceivable;
        assertGe(boxAfter * int256(supply), box * int256(supplyAfter), "I2");
    }

    /// @dev Requests of an earlier hour wait together with the shares that came back.
    function test_sharesComeBackToTheWaitingRequests() public {
        _exit(alice, 1000e18);
        _closeNextRound();
        _closeExit(vault.command(vault.exitCommand()).size / lot / 2, PRICE, PRICE);
        _exit(bob, 500e18);
        uint256 bobBatch = q.exitRequest(2).batch;
        vm.warp(NEXT + 1 hours + 1 minutes);
        q.finalizeRound();

        Round memory r = q.round(NEXT);
        assertEq(r.carryBatch, bobBatch);
        assertEq(q.batch(bobBatch).shares, 500e18 + r.exitSharesReturned);
        uint256 next = q.carryExit(1);
        assertEq(q.exitRequest(next).batch, bobBatch);

        oracle.setLastHour(NEXT + 1 hours);
        vm.warp(NEXT + 1 hours + 10 minutes);
        q.closeRound();
        assertEq(q.round(NEXT + 1 hours).exitShares, 500e18 + r.exitSharesReturned);
    }

    // ---------------------------------------------------------------- claims

    function test_claimBeforeTheFinal() public {
        _exit(alice, 1000e18);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimExit(1);
        _closeNextRound();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimExit(1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 2));
        q.claimExit(2);
    }

    /// @dev Anyone claims, the owner gets the USDG, as far as it arrived, in parts.
    function test_claimByAnotherAsTheMoneyArrives() public {
        _exit(alice, 1000e18);
        Round memory r = _finalExitRound(type(uint256).max);
        uint256 atLighter = r.exitUsdg - r.exitUsdgFunded;
        assertGt(r.exitUsdgFunded, 0, "the sale of the asset is in the vault");
        assertGt(atLighter, 0);

        vm.prank(stranger2);
        assertEq(q.claimExit(1), r.exitUsdgFunded);
        assertEq(usdg.balanceOf(alice), r.exitUsdgFunded);
        assertEq(usdg.balanceOf(stranger2), 0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimExit(1);

        // A part arrives, then the rest.
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + atLighter / 2);
        vault.collect();
        uint256 arrived = q.round(NEXT).exitUsdgFunded - r.exitUsdgFunded;
        assertLt(arrived, atLighter);
        (uint256 now_, uint256 waiting,) = q.previewExit(1);
        assertEq(now_, arrived);
        assertEq(waiting, atLighter - arrived);
        vm.prank(stranger2);
        q.claimExit(1);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + atLighter);
        vault.collect();
        vm.prank(stranger2);
        q.claimExit(1);

        assertEq(usdg.balanceOf(alice), r.exitUsdg);
        assertEq(q.exitRequest(1).usdgPaid, r.exitUsdg);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.claimExit(1);
    }

    /// @dev FV that was not closed waits for the next round. Anyone makes it a request of the owner.
    function test_sharesThatCameBackLeaveLater() public {
        _exit(alice, 1000e18);
        _exit(bob, 3000e18);
        _closeNextRound();
        _closeExit(vault.command(vault.exitCommand()).size / lot / 2, PRICE, PRICE);
        q.finalizeRound();
        Round memory r = q.round(NEXT);
        assertApproxEqRel(r.exitSharesReturned, 2000e18, 0.01e18, "half came back");
        assertApproxEqRel(r.exitUsdg, 2000e6, 0.01e18, "half was paid");
        (,,, uint256 waitingExit) = q.liveBatches();
        assertEq(r.carryBatch, waitingExit);
        assertEq(q.batch(waitingExit).shares, r.exitSharesReturned);
        (,, uint256 sharesWaiting) = q.previewExit(1);
        uint256 part = Math.mulDiv(r.exitSharesReturned, 1000e18, 4000e18);
        assertEq(sharesWaiting, part);

        vm.expectEmit(address(q));
        emit IGedhoQueue.ExitCarried(1, 3, part);
        vm.prank(stranger2);
        uint256 next = q.carryExit(1);
        assertEq(next, 3);
        ExitRequest memory n = q.exitRequest(next);
        assertEq(n.owner, alice);
        assertEq(n.batch, r.carryBatch);
        assertEq(n.shares, part);
        assertEq(q.exitRequest(1).next, next);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.carryExit(1);
        (,, sharesWaiting) = q.previewExit(1);
        assertEq(sharesWaiting, 0);

        // The old request is still paid, the new one leaves in the next round without bob asking.
        _arrive();
        assertApproxEqRel(q.claimExit(1), 500e6, 0.01e18);
        Round memory second = _finalExitRound(type(uint256).max);
        assertEq(second.exitShares, r.exitSharesReturned);
        _arrive();
        uint256 paid = q.claimExit(next);
        assertEq(paid, Math.mulDiv(second.exitUsdg, part, r.exitSharesReturned));
        q.carryExit(2);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestTaken.selector, 4));
        q.cancelExit(4);
    }

    /// @dev A carried request can be cancelled while its batch waits.
    function test_carriedRequestCanBeCancelled() public {
        _exit(alice, 1000e18);
        Round memory r = _finalExitRound(0);
        assertLt(r.exitUsdg, 1e6, "only what rounding left");
        uint256 next = q.carryExit(1);
        vm.prank(alice);
        q.cancelExit(next);
        assertEq(vault.balanceOf(alice), r.exitSharesReturned);
        assertEq(q.batch(r.carryBatch).shares, 0);
    }

    function test_nothingToCarry() public {
        _exit(alice, 1000e18);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.carryExit(1);
        _finalExitRound(type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.carryExit(1);
    }

    /// forge-config: default.fuzz.runs = 300
    function testFuzz_partsNeverExceedTheRound(uint256[3] memory amounts, uint256 filled) public {
        address[3] memory owners = [alice, bob, makeAddr("gedho.carol")];
        for (uint256 i; i < 3; ++i) {
            _exit(owners[i], bound(amounts[i], 1e18, 2000e18));
        }
        _closeNextRound();
        _closeExit(bound(filled, 0, vault.command(vault.exitCommand()).size / lot), PRICE, PRICE);
        q.finalizeRound();
        _arrive();
        Round memory r = q.round(NEXT);

        uint256 paid;
        uint256 carried;
        for (uint256 i = 1; i <= 3; ++i) {
            (uint256 usdgNow,,) = q.previewExit(i);
            if (usdgNow != 0) paid += q.claimExit(i);
            (,, uint256 waiting) = q.previewExit(i);
            if (waiting != 0) carried += q.exitRequest(q.carryExit(i)).shares;
        }
        assertLe(paid, r.exitUsdgFunded, "I11");
        assertLe(carried, r.exitSharesReturned, "I11");
        assertLe(r.exitUsdgFunded - paid, 3, "each part loses less than one unit");
        Batch memory b = q.batch(r.carryBatch);
        assertEq(b.shares, r.exitSharesReturned);
    }
}
