// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {
    Batch,
    EntryChoice,
    EntryPayout,
    EntryRequest,
    Status
} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice Requests to enter, their batches, and cancelling them.
contract QueueEntryTest is QueueSetup {
    function test_requestWithUsdg() public {
        usdg.mint(alice, 100e6);
        vm.prank(alice);
        usdg.approve(address(q), 100e6);
        EntryChoice memory choice = _shares();
        vm.expectEmit(address(q));
        emit IGedhoQueue.EntryRequested(1, alice, 1, 100e6, 0, choice);
        vm.prank(alice);
        assertEq(q.requestEntry(100e6, 0, alice, choice), 1);

        EntryRequest memory r = q.entryRequest(1);
        assertEq(r.owner, alice);
        assertEq(r.batch, 1);
        assertEq(r.usdg, 100e6);
        assertEq(r.asset, 0);
        assertEq(r.value, 100e6);
        assertFalse(r.cancelled);
        assertEq(usdg.balanceOf(address(q)), 100e6);
        Batch memory b = q.batch(1);
        assertEq(b.hour, HOUR);
        assertEq(b.usdg, 100e6);
        assertEq(b.value, 100e6);
        assertEq(q.waitingValue(), 100e6);
        (uint256 newEntry, uint256 waitingEntry,,) = q.liveBatches();
        assertEq(newEntry, 1);
        assertEq(waitingEntry, 0);
    }

    /// @dev The asset counts at the checked price, rounded down.
    function test_requestWithAsset() public {
        uint256 amount = unit / 3;
        _request(alice, 10e6, amount);
        assertEq(q.entryRequest(1).value, 10e6 + Math.mulDiv(amount, PRICE, scale));
        assertEq(asset.balanceOf(address(q)), amount);
    }

    function test_choiceIsKept() public {
        EntryChoice memory choice = EntryChoice(EntryPayout.FixAndUsdg, 3, 0.004e6);
        _request(alice, 100e6, 0, choice);
        EntryRequest memory r = q.entryRequest(1);
        assertEq(uint8(r.choice.payout), uint8(EntryPayout.FixAndUsdg));
        assertEq(r.choice.seriesId, 3);
        assertEq(r.choice.minYieldPrice, 0.004e6);
    }

    /// @dev Anyone pays for an owner, as GedhoZap will.
    function test_requestForAnotherOwner() public {
        usdg.mint(bob, 100e6);
        vm.startPrank(bob);
        usdg.approve(address(q), 100e6);
        q.requestEntry(100e6, 0, alice, _shares());
        vm.stopPrank();
        assertEq(q.entryRequest(1).owner, alice);
    }

    function test_badRequests() public {
        vm.expectRevert(IGedhoQueue.NoOwner.selector);
        q.requestEntry(100e6, 0, address(0), _shares());
        vm.expectRevert(IGedhoQueue.ZeroAmount.selector);
        q.requestEntry(0, 0, alice, _shares());
        usdg.mint(alice, 50e6);
        vm.startPrank(alice);
        usdg.approve(address(q), 50e6);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.BelowMinimum.selector, 50e6 - 1, 50e6));
        q.requestEntry(50e6 - 1, 0, alice, _shares());
        q.requestEntry(50e6, 0, alice, _shares());
        vm.stopPrank();
    }

    function test_heldVaultStillTakesRequests() public {
        vault.setHeld(true);
        _request(alice, 100e6, 0);
    }

    function test_statusesThatRefuse() public {
        Status[3] memory bases = [Status.NoShort, Status.Emergency, Status.WindDown];
        for (uint256 i; i < bases.length; ++i) {
            vault.setBaseStatus(bases[i]);
            vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.StatusForbids.selector, bases[i]));
            q.requestEntry(100e6, 0, alice, _shares());
        }
        vault.setBaseStatus(Status.NoShort);
        vault.setHeld(true);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.StatusForbids.selector, Status.Held));
        q.requestEntry(100e6, 0, alice, _shares());
    }

    /// @dev One address alone can fill the vault up to the largest value.
    function test_oneAddressFillsTheVault() public {
        uint256 room = market.maxValue() - uint256(vault.nav());
        _request(alice, room / 2, 0);
        _request(alice, room - room / 2, 0);
        usdg.mint(alice, 50e6);
        vm.startPrank(alice);
        usdg.approve(address(q), 50e6);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.VaultFull.selector, 0));
        q.requestEntry(50e6, 0, alice, _shares());
        vm.stopPrank();
    }

    function test_cancelledRequestsMakeRoom() public {
        uint256 room = market.maxValue() - uint256(vault.nav());
        _request(alice, room, 0);
        vm.prank(alice);
        q.cancelEntry(1);
        _request(bob, room, 0);
    }

    // ---------------------------------------------------------------- batches

    function test_requestsOfOneHourShareABatch() public {
        _request(alice, 100e6, 0);
        vm.warp(HOUR + 59 minutes);
        _request(bob, 200e6, 0);
        assertEq(q.entryRequest(2).batch, 1);
        assertEq(q.batch(1).usdg, 300e6);
    }

    function test_olderBatchesWaitTogether() public {
        _request(alice, 100e6, 0);
        vm.warp(HOUR + 1 hours);
        _request(bob, 200e6, 0);
        (uint256 newEntry, uint256 waitingEntry,,) = q.liveBatches();
        assertEq(newEntry, 2);
        assertEq(waitingEntry, 1);

        vm.warp(HOUR + 2 hours);
        usdg.mint(alice, 300e6);
        vm.prank(alice);
        usdg.approve(address(q), 300e6);
        vm.expectEmit(address(q));
        emit IGedhoQueue.BatchMerged(2, 1);
        vm.prank(alice);
        q.requestEntry(300e6, 0, alice, _shares());
        (newEntry, waitingEntry,,) = q.liveBatches();
        assertEq(newEntry, 3);
        assertEq(waitingEntry, 1);
        assertEq(q.batch(2).parent, 1);
        assertEq(q.batch(1).usdg, 300e6);
        assertEq(q.batch(1).value, 300e6);
    }

    // ---------------------------------------------------------------- cancel

    function test_cancel() public {
        _request(alice, 100e6, unit / 10);
        vm.expectEmit(address(q));
        emit IGedhoQueue.EntryCancelled(1, alice);
        vm.prank(alice);
        q.cancelEntry(1);
        assertTrue(q.entryRequest(1).cancelled);
        assertEq(usdg.balanceOf(alice), 100e6);
        assertEq(asset.balanceOf(alice), unit / 10);
        assertEq(q.batch(1).value, 0);
        assertEq(q.waitingValue(), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.cancelEntry(1);
    }

    function test_onlyTheOwnerCancels() public {
        _request(alice, 100e6, 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NotOwner.selector, 1));
        q.cancelEntry(1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 7));
        q.cancelEntry(7);
    }

    /// @dev A merged request leaves the batch that holds it now.
    function test_cancelAfterAMerge() public {
        _request(alice, 100e6, 0);
        vm.warp(HOUR + 1 hours);
        _request(bob, 200e6, 0);
        vm.warp(HOUR + 2 hours);
        _request(alice, 50e6, 0);
        vm.prank(bob);
        q.cancelEntry(2);
        assertEq(q.batch(1).usdg, 100e6);
    }

    /// @dev Any status, also a wind-down.
    function test_cancelInAnyStatus() public {
        _request(alice, 100e6, 0);
        vault.setBaseStatus(Status.WindDown);
        vm.prank(alice);
        q.cancelEntry(1);
    }

    function test_noCancelAfterTheRoundTookIt() public {
        _request(alice, 100e6, 0);
        _closeNextRound();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestTaken.selector, 1));
        q.cancelEntry(1);
    }
}
