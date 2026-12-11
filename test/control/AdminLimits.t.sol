// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {Status} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "../queue/QueueSetup.sol";
import {SeriesSetup} from "../series/SeriesSetup.sol";

/// @notice What Admin can do at once does not stop a holder: Admin cannot pause, and closing the
/// short leaves claims open.
contract QueueAdminLimitTest is QueueSetup {
    address internal holder = makeAddr("gedho.holder");

    function test_adminCannotStopClaims() public {
        uint256 entry = _request(alice, 600e6, 0);
        vm.prank(holder);
        vault.transfer(bob, 5e18);
        vm.startPrank(bob);
        vault.approve(address(q), 5e18);
        uint256 exit = q.requestExit(5e18, bob);
        vm.stopPrank();
        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        _closeExit(_allFilled(), PRICE, PRICE);
        q.finalizeRound();

        vm.startPrank(admin);
        vm.expectRevert(IGedhoControl.NotGuardian.selector);
        control.pause();
        vault.closeAll();
        vm.stopPrank();
        assertEq(uint8(vault.status()), uint8(Status.Emergency));

        vm.prank(stranger);
        (uint256 shares,,) = q.claimEntry(entry);
        assertGt(shares, 0);
        assertGt(vault.balanceOf(alice), 0);
        vm.prank(stranger);
        assertGt(q.claimExit(exit), 0);
        assertGt(usdg.balanceOf(bob), 0);
    }
}

/// @notice Admin cannot stop a merge either.
contract SeriesAdminLimitTest is SeriesSetup {
    function test_adminCannotStopMerges() public {
        _openAt(1.25e18);
        _split(alice, 100e18);

        vm.startPrank(admin);
        vm.expectRevert(IGedhoControl.NotGuardian.selector);
        control.pause();
        vault.closeAll();
        vm.stopPrank();
        assertEq(uint8(vault.status()), uint8(Status.Emergency));

        uint256 before = vault.balanceOf(alice);
        _merge(alice, 100e18);
        assertGt(vault.balanceOf(alice), before);
    }
}
