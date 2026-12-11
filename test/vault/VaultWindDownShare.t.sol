// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {VaultWindDownSetup} from "./VaultWindDownSetup.sol";

/// @notice USDG that arrives pays the tickets of others first, then every share. A share earns the same
/// whenever it is burned.
contract VaultWindDownShareTest is VaultWindDownSetup {
    address internal holder = makeAddr("gedho.holder");
    address internal alice = makeAddr("gedho.alice");
    uint256 internal supply;

    /// @dev 120 USDG in the vault: 100 of capital and 20 of the box.
    function setUp() public override {
        super.setUp();
        Book memory b = vault.book();
        b.capitalCash = 100e6;
        b.boxCash = 20e6;
        vault.setBook(b);
        deal(address(usdg), address(vault), 120e6);
        vm.prank(holder);
        vault.transfer(alice, 1000e18);
        supply = vault.totalSupply();
    }

    function _perShare(uint256 usdgAmount) internal view returns (uint256) {
        return Math.mulDiv(usdgAmount, P.SHARE_PRICE_SCALE, supply);
    }

    function _claim(address owner, uint256 shares) internal returns (uint256 got) {
        vm.prank(owner);
        (got,) = vault.windDownClaim(shares);
    }

    // ---------------------------------------------------------------- sharing

    function test_onlyInTheWindDown() public {
        bytes memory forbidden =
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Normal);
        vm.expectRevert(forbidden);
        vault.windDownDistribute();
        vm.expectRevert(forbidden);
        vault.windDownClaim(0);
    }

    function test_moneyOfTheVaultIsSharedOnce() public {
        _windDown();
        vm.expectEmit(address(vault));
        emit IVaultEvents.WindDownReceived(120e6, 0, _perShare(120e6), 0);
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 120e6);
        (got,) = vault.windDownDistribute();
        assertEq(got, 0);
        (uint256 perShare,) = vault.windDownPerShare();
        assertEq(perShare, _perShare(120e6));
    }

    /// @dev Money for the queue and the series is paid first, also from the money that was in the vault.
    function test_ticketsOfOthersFirst() public {
        vault.askForQueue(WithdrawalPurpose.ExitPayout, HOUR, 50e6);
        _windDown();
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 70e6);
        assertEq(standIn.fundings()[0].exitUsdg, 50e6);
        assertEq(usdg.balanceOf(address(standIn)), 50e6);
    }

    /// @dev While a ticket of others is not full, nothing more is shared.
    function test_nothingSharedWhileTicketsWait() public {
        vault.askForQueue(WithdrawalPurpose.EntryRefund, HOUR, 500e6);
        _windDown();
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 0);
        assertEq(vault.ticket(1).received, 120e6);
        usdg.mint(address(vault), 400e6);
        (got,) = vault.windDownDistribute();
        assertEq(got, 20e6);
    }

    /// @dev Tickets of the vault itself are not filled: their money is shared instead.
    function test_fundingSweepAndCapitalTicketsStayOpen() public {
        uint256 ticketId = vault.openCapitalTicket(30e6);
        _windDown();
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 120e6);
        assertEq(vault.ticket(ticketId).received, 0);
    }

    /// @dev The fee that was not sent is shared once, also its part that comes from Lighter later.
    function test_forfeitedFeeIsSharedOnce() public {
        usdg.mint(address(vault), 7e6);
        uint256 ticketId = vault.forceFee(7e6, 3e6);
        _windDown();
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 127e6);
        usdg.mint(address(vault), 3e6);
        (got,) = vault.windDownDistribute();
        assertEq(got, 3e6);
        assertEq(vault.ticket(ticketId).received, 0);
    }

    /// @dev USDG that Lighter holds for the vault comes in with the next call, whoever asked for it.
    function test_moneyThatArrivesLaterAndFromOthers() public {
        _windDown();
        vault.windDownDistribute();
        usdg.mint(stranger, 10e6);
        vm.prank(stranger);
        usdg.transfer(address(vault), 10e6);
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 10e6);
    }

    /// @dev A Lighter that answers with nothing does not stop the sharing.
    function test_lighterWithAnEmptyAnswer() public {
        _windDown();
        vm.mockCall(
            address(lighter), abi.encodeWithSelector(IZkLighter.getPendingBalance.selector), ""
        );
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 120e6);
    }

    /// @dev collect() pays only the tickets of others, and never counts what the shares are owed.
    function test_collectLeavesTheSharesAlone() public {
        _windDown();
        vault.windDownDistribute();
        assertEq(vault.collect(), 0);
        assertEq(_claim(alice, 1000e18), Math.mulDiv(1000e18, _perShare(120e6), 1e30));
    }

    // ---------------------------------------------------------------- claims

    function test_claimBurnsAndPays() public {
        _windDown();
        vault.windDownDistribute();
        uint256 expected = Math.mulDiv(1000e18, _perShare(120e6), P.SHARE_PRICE_SCALE);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WindDownClaimed(alice, 1000e18, expected, 0);
        assertEq(_claim(alice, 1000e18), expected);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(usdg.balanceOf(alice), expected);
        assertEq(_claim(alice, 0), 0);
    }

    /// @dev Who burns first gets no more: money that comes later is paid with a call of zero.
    function test_orderDoesNotMatter() public {
        _windDown();
        vault.windDownDistribute();
        uint256 early = _claim(alice, 1000e18);
        usdg.mint(address(vault), 600e6);
        vault.windDownDistribute();
        uint256 late = _claim(holder, 1000e18);
        uint256 more = _claim(alice, 0);
        assertEq(early + more, late);
        assertEq(late, Math.mulDiv(1000e18, _perShare(720e6), P.SHARE_PRICE_SCALE));
    }

    /// @dev Burns are not transfers, so the pause does not stop them.
    function test_claimDuringAPause() public {
        _windDown();
        vault.windDownDistribute();
        vm.prank(guardian);
        control.pause();
        assertGt(_claim(alice, 1000e18), 0);
    }

    /// @dev All claims together never take more than was shared.
    function test_paidNeverAboveShared() public {
        _windDown();
        vault.windDownDistribute();
        uint256 paid = _claim(alice, 1000e18);
        paid += _claim(holder, vault.balanceOf(holder));
        paid += _claim(P.DEAD, 0);
        assertLe(paid, 120e6);
        assertEq(usdg.balanceOf(address(vault)), 120e6 - paid);
    }

    // ---------------------------------------------------------------- the asset

    /// @dev The asset that was not sold in 30 days is shared like USDG, with 18 more decimals per share.
    function test_assetSharedAfter30Days() public {
        _windDown();
        uint256 held = asset.balanceOf(address(vault));
        assertGt(held, 0);
        (, uint256 got) = vault.windDownDistribute();
        assertEq(got, 0);

        vm.warp(block.timestamp + P.WIND_DOWN_ASSET_AFTER);
        (, got) = vault.windDownDistribute();
        assertEq(got, held);
        assertEq(vault.book().asset, 0);
        (, uint256 perShare) = vault.windDownPerShare();
        assertEq(perShare, Math.mulDiv(held, 1e36, supply));
        vm.prank(alice);
        (, uint256 assetPaid) = vault.windDownClaim(1000e18);
        assertEq(assetPaid, Math.mulDiv(1000e18, perShare, 1e36));
        assertEq(asset.balanceOf(alice), assetPaid);
        (, got) = vault.windDownDistribute();
        assertEq(got, 0, "what was paid is not shared again");
    }
}
