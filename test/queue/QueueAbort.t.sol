// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {Round, RoundPhase} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice A wind-down aborts the open round. Entries are claimed as after a final round, and the
/// owners of exits cancel them to get their shares back.
contract QueueAbortTest is QueueSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    /// @dev What the vault gives back when it aborts the round.
    function _abort(uint256 shares, uint256 usdgNow, uint256 usdgLater, uint256 assetBack)
        internal
    {
        uint256 exitShares = q.round(q.openRound()).exitShares;
        vault.mint(address(q), shares);
        usdg.mint(address(q), usdgNow);
        asset.mint(address(q), assetBack);
        vm.startPrank(address(vault));
        q.abortRound(shares, usdgNow + usdgLater, assetBack, exitShares);
        q.fundRound(NEXT, 0, usdgNow);
        vm.stopPrank();
    }

    function _requestExit(address owner, uint256 shares) internal returns (uint256 id) {
        vault.mint(owner, shares);
        vm.startPrank(owner);
        vault.approve(address(q), shares);
        id = q.requestExit(shares, owner);
        vm.stopPrank();
    }

    function test_onlyTheVaultAborts() public {
        _request(alice, 100e6, 0);
        _closeNextRound();
        vm.expectRevert(IGedhoQueue.NotVault.selector);
        q.abortRound(0, 0, 0, 0);
    }

    function test_abortNeedsAnOpenRound() public {
        vm.prank(address(vault));
        vm.expectRevert(IGedhoQueue.NoOpenRound.selector);
        q.abortRound(0, 0, 0, 0);
    }

    function test_abortEndsTheRound() public {
        _request(alice, 600e6, 0);
        _closeNextRound();
        assertEq(q.waitingValue(), 600e6);

        vault.mint(address(q), 500e18);
        vm.prank(address(vault));
        vm.expectEmit(address(q));
        emit IGedhoQueue.RoundAborted(NEXT, 500e18, 30e6, 2e15, 0);
        q.abortRound(500e18, 30e6, 2e15, 0);

        Round memory r = q.round(NEXT);
        assertEq(uint8(r.phase), uint8(RoundPhase.Aborted));
        assertEq(q.openRound(), 0);
        assertEq(q.waitingValue(), 0);
        assertEq(r.sharesMinted, 500e18);
        assertEq(r.refundUsdg, 30e6);
        assertEq(r.refundAsset, 2e15);
    }

    /// @dev The same parts as after a final round, and USDG that comes later is claimed again.
    function test_entriesClaimTheirParts() public {
        _request(alice, 600e6, 0);
        _request(bob, 400e6, 0);
        _closeNextRound();
        _abort(900e18, 20e6, 30e6, 5e15);
        Round memory r = q.round(NEXT);

        (uint256 shares, uint256 refundUsdg, uint256 refundAsset) = q.claimEntry(1);
        assertEq(shares, 900e18 * 600e6 / r.entryValue);
        assertEq(refundUsdg, 20e6 * 600e6 / r.entryValue);
        assertEq(refundAsset, 5e15 * 600e6 / r.entryValue);
        assertEq(vault.balanceOf(alice), shares);
        (,,, uint256 waiting) = q.previewEntry(1);
        assertEq(waiting, 50e6 * 600e6 / r.entryValue - refundUsdg);

        usdg.mint(address(q), 30e6);
        vm.prank(address(vault));
        q.fundRound(NEXT, 0, 30e6);
        (, refundUsdg,) = q.claimEntry(1);
        assertEq(refundUsdg, 50e6 * 600e6 / r.entryValue - 20e6 * 600e6 / r.entryValue);
        q.claimEntry(2);
        assertEq(vault.balanceOf(bob), 900e18 * 400e6 / r.entryValue);
    }

    function test_takenEntriesCannotBeCancelled() public {
        _request(alice, 600e6, 0);
        _closeNextRound();
        _abort(500e18, 0, 0, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestTaken.selector, 1));
        q.cancelEntry(1);
    }

    /// @dev The shares of the exits came back whole. The owners take them back, and nothing is paid.
    function test_exitsAreCancelledByTheirOwners() public {
        uint256 first = _requestExit(alice, 300e18);
        uint256 second = _requestExit(bob, 200e18);
        _closeNextRound();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestTaken.selector, first));
        q.cancelExit(first);

        _abort(0, 0, 0, 0);
        assertEq(q.round(NEXT).exitSharesReturned, 500e18);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, first));
        q.claimExit(first);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, first));
        q.carryExit(first);

        vm.prank(alice);
        q.cancelExit(first);
        vm.prank(bob);
        q.cancelExit(second);
        assertEq(vault.balanceOf(alice), 300e18);
        assertEq(vault.balanceOf(bob), 200e18);
        assertEq(vault.balanceOf(address(q)), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, first));
        q.cancelExit(first);
    }

    /// @dev Requests that no round took are cancelled as always.
    function test_waitingRequestsAreCancelledAsAlways() public {
        _request(alice, 600e6, 0);
        _closeNextRound();
        _request(bob, 100e6, 0);
        uint256 exit = _requestExit(bob, 50e18);
        _abort(500e18, 0, 0, 0);

        vm.startPrank(bob);
        q.cancelEntry(2);
        q.cancelExit(exit);
        vm.stopPrank();
        assertEq(usdg.balanceOf(bob), 100e6);
        assertEq(vault.balanceOf(bob), 50e18);
        assertEq(q.waitingValue(), 0);
    }
}
