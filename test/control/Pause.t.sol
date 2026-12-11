// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoAccess} from "../../src/interfaces/IGedhoControl.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {EntryChoice, Round, RoundPhase} from "../../src/types/GedhoTypes.sol";
import {OracleSetup} from "../oracle/OracleSetup.sol";
import {QueueSetup} from "../queue/QueueSetup.sol";
import {SeriesSetup} from "../series/SeriesSetup.sol";

/// @notice During a pause the queue takes and pays nothing, but a round that already traded finishes.
contract QueuePauseTest is QueueSetup {
    address internal holder = makeAddr("gedho.holder");

    function _pause() internal {
        vm.prank(guardian);
        control.pause();
    }

    function _exitRequest(address owner, uint256 shares) internal returns (uint256 requestId) {
        vm.prank(holder);
        vault.transfer(owner, shares);
        vm.startPrank(owner);
        vault.approve(address(q), shares);
        requestId = q.requestExit(shares, owner);
        vm.stopPrank();
    }

    function test_everyUserFlowStops() public {
        uint256 entry = _request(alice, 100e6, 0);
        uint256 exit = _exitRequest(bob, 5e18);
        _pause();
        EntryChoice memory choice = _shares();

        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.requestEntry(1e6, 0, alice, choice);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.requestExit(1e18, bob);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.cancelEntry(entry);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.cancelExit(exit);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.claimEntry(entry);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.claimExit(exit);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.carryExit(exit);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.closeRound();

        vm.prank(admin);
        control.unpause();
        vm.prank(alice);
        q.cancelEntry(entry);
        assertEq(usdg.balanceOf(alice), 100e6);
    }

    /// @dev Entries become FV and exits are burned, so that no short stays open for them. Claims wait
    /// until the pause ends by itself.
    function test_roundThatTradedFinishes() public {
        uint256 entry = _request(alice, 600e6, 0);
        _exitRequest(bob, 5e18);
        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        _closeExit(_allFilled(), PRICE, PRICE);
        uint64 hour = q.openRound();
        _pause();

        q.finalizeRound();
        Round memory r = q.round(hour);
        assertEq(uint8(r.phase), uint8(RoundPhase.Finalized));
        assertGt(r.sharesMinted, 0);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        q.claimEntry(entry);

        vm.warp(block.timestamp + 14 days);
        q.claimEntry(entry);
        assertGt(vault.balanceOf(alice), 0);
    }
}

/// @notice During a pause FV, Fix and Yield stay where they are, and only the guardian or Admin settles.
contract SeriesPauseTest is SeriesSetup {
    ISeriesToken internal fix;
    ISeriesToken internal yield;

    function setUp() public override {
        super.setUp();
        _openAt(1.25e18);
        _split(alice, 100e18);
        (fix, yield) = _tokens();
        vm.prank(guardian);
        control.pause();
    }

    function test_packsAndRedemptionsStop() public {
        vm.startPrank(alice);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        series.split(1e18, alice);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        series.merge(1e18, alice);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        series.redeemFix(1, 1e18, alice);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        series.redeemYield(1, 1e18, alice);
        vm.stopPrank();
        vm.expectRevert(IGedhoAccess.Paused.selector);
        series.openSeries();
    }

    function test_tokensDoNotMoveBetweenUsers() public {
        vm.startPrank(alice);
        vm.expectRevert(ISeriesToken.Paused.selector);
        fix.transfer(bob, 1e18);
        vm.expectRevert(ISeriesToken.Paused.selector);
        yield.transfer(bob, 1e18);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        vault.transfer(bob, 1e18);
        vm.stopPrank();

        vm.prank(admin);
        control.unpause();
        vm.startPrank(alice);
        fix.transfer(bob, 1e18);
        yield.transfer(bob, 1e18);
        vault.transfer(bob, 1e18);
        vm.stopPrank();
        assertEq(fix.balanceOf(bob), 1e18);
    }

    /// @dev Permit only sets an allowance.
    function test_permitStillWorks() public {
        (address owner, uint256 key) = makeAddrAndKey("gedho.owner");
        bytes32 permit = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                owner,
                bob,
                5e18,
                0,
                block.timestamp
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), permit)));
        vault.permit(owner, bob, 5e18, block.timestamp, v, r, s);
        assertEq(vault.allowance(owner, bob), 5e18);
    }

    function test_onlyGuardianOrAdminSettles() public {
        _setMoney(12_525e6, 100e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        // The pause of setUp ended by itself on the way to maturity.
        vm.prank(guardian);
        control.pause();
        vm.prank(stranger);
        vm.expectRevert(IGedhoAccess.NotGuardianOrAdmin.selector);
        series.settle();
        vm.prank(guardian);
        series.settle();
        assertTrue(series.seriesInfo(1).settled);
    }
}

/// @notice During a pause the short is still looked after: reports arrive, and the protections run.
contract OraclePauseTest is OracleSetup {
    function test_reportsAndProtectionsRun() public {
        vm.prank(guardian);
        control.pause();
        vm.warp(HOUR + 1 hours + 1 minutes);
        _both(_hourly(HOUR + 1 hours));
        assertEq(oracle.lastNumber(), 1);

        // Not stopped by the pause: guard() and emergencyExit() judge the price, and the adjustment is for
        // the operator.
        vm.expectPartialRevert(IVaultErrors.PriceBelowTrigger.selector);
        vault.guard(0);
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.startAdjustment();
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.OperatorNotSilent.selector, HOUR + 1 hours)
        );
        vault.emergencyExit();
        // A reset changes the market and waits, also for the operator.
        address operator = makeAddr("gedho.operator");
        vault.forceOperator(operator, true);
        vm.startPrank(operator);
        vm.expectRevert(IGedhoAccess.Paused.selector);
        vault.prepareReset();
        vm.expectRevert(IGedhoAccess.Paused.selector);
        vault.startReset();
        vm.stopPrank();
    }
}
