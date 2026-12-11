// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {
    Book,
    Command,
    CommandKind,
    EntryChoice,
    EntryPayout,
    Round,
    RoundPhase,
    Status
} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice The round takes the waiting entries, finalizes them, and their owners claim.
contract QueueRoundTest is QueueSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    // ---------------------------------------------------------------- close

    function test_closeTakesTheWaitingEntries() public {
        _request(alice, 600e6, 0);
        _request(bob, 400e6, 0);
        _nextHour();
        _request(alice, 70e6, 0);

        vm.expectEmit(address(q));
        emit IGedhoQueue.BatchTaken(1, NEXT);
        q.closeRound();

        assertEq(q.openRound(), NEXT);
        Round memory r = q.round(NEXT);
        assertEq(uint8(r.phase), uint8(RoundPhase.Executing));
        assertEq(r.hour, NEXT);
        assertEq(r.entryBatch, 1);
        assertEq(r.entryCommandId, 1);
        assertEq(r.entryUsdg, 1000e6);
        assertEq(r.entryValue, 1000e6);
        assertEq(r.entryPrice, PRICE);
        assertEq(r.assetPrice, PRICE);
        assertEq(r.sharePrice, vault.sharePrice());
        assertEq(q.batch(1).roundHour, NEXT);
        assertEq(usdg.balanceOf(address(q)), 70e6, "the request of this hour waits");
        assertEq(usdg.allowance(address(q), address(vault)), 0);
        assertEq(vault.entryCommand(), 1);
        (uint256 newEntry, uint256 waitingEntry,,) = q.liveBatches();
        assertEq(newEntry, 2);
        assertEq(waitingEntry, 0);
    }

    function test_closeOnlyBetweenMinutesFiveAndTwenty() public {
        _request(alice, 100e6, 0);
        _nextHour();
        vm.warp(NEXT + 5 minutes - 1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        vm.warp(NEXT + 20 minutes + 1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        vm.warp(NEXT + 20 minutes);
        q.closeRound();
    }

    function test_closeNeedsTheReportOfTheHour() public {
        _request(alice, 100e6, 0);
        vm.warp(NEXT + 10 minutes);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
    }

    function test_closeWaitsForCommandsOfTheVault() public {
        _request(alice, 100e6, 0);
        _nextHour();
        Command memory c;
        c.kind = CommandKind.Adjust;
        vault.issueCommand(c);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
    }

    function test_closeWaitsForTheSettlement() public {
        _request(alice, 100e6, 0);
        _nextHour();
        seriesInfo.setSeries(uint64(block.timestamp), false);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        seriesInfo.setSeries(uint64(block.timestamp), true);
        q.closeRound();
    }

    function test_runningSeriesDoesNotStopIt() public {
        _request(alice, 100e6, 0);
        _nextHour();
        seriesInfo.setSeries(uint64(block.timestamp + 1), false);
        q.closeRound();
    }

    function test_closeAfterLighterStopped() public {
        _request(alice, 100e6, 0);
        _nextHour();
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vm.expectRevert(IGedhoQueue.LighterStopped.selector);
        q.closeRound();
    }

    function test_closeRefusedWhileHeld() public {
        _request(alice, 100e6, 0);
        _nextHour();
        vault.setHeld(true);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.StatusForbids.selector, Status.Held));
        q.closeRound();
    }

    function test_nothingToTake() public {
        _nextHour();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        _request(alice, 100e6, 0);
        vm.prank(alice);
        q.cancelEntry(1);
        _nextHour();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT + 1 hours));
        q.closeRound();
    }

    /// @dev Without a short in the vault the entries wait, with their money in the queue.
    function test_entriesWaitWhenTheVaultCannotTakeThem() public {
        _request(alice, 100e6, 0);
        _nextHour();
        vault.setBaseStatus(Status.NoShort);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();

        vault.setBaseStatus(Status.Normal);
        vault.setPoolPrice(0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        assertEq(usdg.balanceOf(address(q)), 100e6);
        assertEq(usdg.allowance(address(q), address(vault)), 0);
        assertEq(q.batch(1).roundHour, 0);

        vault.setPoolPrice(PRICE);
        q.closeRound();
    }

    function test_oneRoundAtATime() public {
        _request(alice, 100e6, 0);
        _closeNextRound();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundExecuting.selector, NEXT));
        q.closeRound();
    }

    // ---------------------------------------------------------------- finalize

    function test_finalize() public {
        _request(alice, 600e6, 0);
        _request(bob, 400e6, 0);
        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();

        q.finalizeRound();

        Round memory r = q.round(NEXT);
        assertEq(uint8(r.phase), uint8(RoundPhase.Finalized));
        assertEq(q.openRound(), 0);
        assertEq(vault.balanceOf(address(q)), r.sharesMinted);
        assertApproxEqRel(r.sharesMinted, 1000e18, 0.001e18);
        assertEq(usdg.balanceOf(address(q)), r.refundUsdgFunded);
        assertGe(vault.nav() * int256(supply), nav * int256(vault.effectiveSupply()), "I3");
        assertEq(q.waitingValue(), 0);
    }

    function test_finalizeWithoutRound() public {
        vm.expectRevert(IGedhoQueue.NoOpenRound.selector);
        q.finalizeRound();
    }

    function test_finalizeWaitsForTheReport() public {
        _request(alice, 100e6, 0);
        _closeNextRound();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, 1));
        q.finalizeRound();
    }

    function test_nextRoundAfterTheFinal() public {
        _request(alice, 100e6, 0);
        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundExecuting.selector, NEXT));
        q.closeRound();
        q.finalizeRound();
        _request(bob, 100e6, 0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RoundNotReady.selector, NEXT));
        q.closeRound();
        _closeNextRound();
    }

    function test_onlyTheVaultFundsARound() public {
        vm.expectRevert(IGedhoQueue.NotVault.selector);
        q.fundRound(NEXT, 0, 1);
    }

    // ---------------------------------------------------------------- claims

    function test_claimBeforeTheFinal() public {
        _request(alice, 100e6, 0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimEntry(1);
        _closeNextRound();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimEntry(1);
    }

    /// @dev Anyone claims, and everything goes to the owner.
    function test_claimByAnotherGoesToTheOwner() public {
        _request(alice, 600e6, 0);
        _request(bob, 400e6, 0);
        Round memory r = _finalRound();

        vm.prank(bob);
        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = q.claimEntry(1);
        assertEq(shares, r.sharesMinted * 600e6 / r.entryValue);
        assertEq(refundUsdg, r.refundUsdgFunded * 600e6 / r.entryValue);
        assertEq(refundAsset, r.refundAsset * 600e6 / r.entryValue);
        assertEq(vault.balanceOf(alice), shares);
        assertEq(usdg.balanceOf(alice), refundUsdg);
        assertEq(asset.balanceOf(alice), refundAsset);
        assertEq(vault.balanceOf(bob), 0);
    }

    /// @dev USDG that arrives later from Lighter is paid with another claim.
    function test_lateUsdgIsClaimedAgain() public {
        _request(alice, 1000e6, 0);
        Round memory r = _finalRound();
        assertGt(r.refundUsdg, r.refundUsdgFunded);
        q.claimEntry(1);
        (,,, uint256 waiting) = q.previewEntry(1);
        assertEq(waiting, r.refundUsdg - r.refundUsdgFunded);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.claimEntry(1);

        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        vault.collect();
        (, uint256 refundUsdg,) = q.claimEntry(1);
        assertEq(refundUsdg, r.refundUsdg - r.refundUsdgFunded);
        assertEq(usdg.balanceOf(alice), r.refundUsdg);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.claimEntry(1);
    }

    /// @dev Another cannot skip the choice of the owner by taking FV. The owner can, after the final.
    function test_choiceCannotBeSkippedByOthers() public {
        _request(alice, 1000e6, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.004e6));
        _finalRound();
        vm.prank(bob);
        (uint256 shares,, uint256 refundAsset) = q.claimEntry(1);
        assertEq(shares, 0);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(asset.balanceOf(alice), refundAsset);
        assertFalse(q.entryRequest(1).sharesPaid);

        vm.prank(alice);
        (shares,,) = q.claimEntry(1);
        assertGt(shares, 0);
        assertEq(vault.balanceOf(alice), shares);
    }

    function test_cancelledRequestHasNothing() public {
        _request(alice, 100e6, 0);
        vm.prank(alice);
        q.cancelEntry(1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.claimEntry(1);
    }

    /// forge-config: default.fuzz.runs = 300
    function testFuzz_partsNeverExceedTheRound(uint256[4] memory amounts, uint256 filled) public {
        address[4] memory owners = [alice, bob, makeAddr("gedho.carol"), makeAddr("gedho.dave")];
        for (uint256 i; i < 4; ++i) {
            uint256 usdgAmount = bound(amounts[i], 50e6, 5000e6);
            uint256 assetAmount = amounts[i] % 3 == 0 ? usdgAmount * scale / PRICE / 2 : 0;
            _request(owners[i], usdgAmount, assetAmount);
        }
        _closeNextRound();
        _execute(bound(filled, 0, _allFilled()), PRICE, PRICE);
        _tradeToNeed(PRICE);
        q.finalizeRound();
        Round memory r = q.round(NEXT);
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        vault.collect();
        r = q.round(NEXT);

        uint256 shares;
        uint256 refundUsdg;
        uint256 refundAsset;
        for (uint256 i; i < 4; ++i) {
            (uint256 s, uint256 u, uint256 a) = q.claimEntry(i + 1);
            shares += s;
            refundUsdg += u;
            refundAsset += a;
        }
        assertLe(shares, r.sharesMinted, "I11");
        assertLe(refundUsdg, r.refundUsdgFunded, "I11");
        assertLe(refundAsset, r.refundAsset, "I11");
        assertGe(vault.balanceOf(address(q)), 0);
        assertEq(vault.balanceOf(address(q)), r.sharesMinted - shares);
        // Each part loses less than one unit of USDG to rounding, and one unit of the shares.
        assertLe(
            r.sharesMinted - shares,
            4 + Math.mulDiv(r.sharesMinted, 4, r.entryValue, Math.Rounding.Ceil)
        );
    }
}
