// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {
    Book,
    Round,
    RoundPhase,
    WithdrawalPurpose,
    WithdrawalTicket
} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice The wind-down aborts the open round. The exit book comes back whole, and the entry book goes
/// back, joins without a price, or joins whole, by how far its command got.
contract QueueWindDownTest is QueueSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    function _lighterStops() internal {
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
    }

    function _requestExit(address owner, uint256 shares) internal returns (uint256 id) {
        vault.mint(owner, shares);
        vm.startPrank(owner);
        vault.approve(address(q), shares);
        id = q.requestExit(shares, owner);
        vm.stopPrank();
    }

    function _cash(Book memory b) internal pure returns (int256) {
        return b.collateral + b.shortNotional + b.adjustment + b.boxReceivable
            + int256(b.capitalCash + b.boxCash);
    }

    // ---------------------------------------------------------------- exits

    function test_exitBookComesBackWhole() public {
        uint256 id = _requestExit(alice, 1000e18);
        _closeNextRound();
        Book memory v = vault.book();
        Book memory l = _leaving();
        uint256 supply = vault.totalSupply();
        assertLt(vault.effectiveSupply(), supply);

        _lighterStops();
        vault.startWindDown();

        Book memory after_ = vault.book();
        assertEq(after_.asset, v.asset + l.asset);
        assertEq(after_.shortSize, v.shortSize + l.shortSize);
        assertEq(after_.collateral, v.collateral + l.collateral);
        assertEq(after_.shortNotional, v.shortNotional + l.shortNotional);
        assertEq(vault.leavingShares(), 0);
        assertEq(vault.effectiveSupply(), supply);
        assertEq(vault.openCommands().length, 0);
        Round memory r = q.round(NEXT);
        assertEq(uint8(r.phase), uint8(RoundPhase.Aborted));
        assertEq(r.exitSharesReturned, 1000e18);

        vm.prank(alice);
        q.cancelExit(id);
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    // ---------------------------------------------------------------- entries

    /// @dev What it holds is not known, so all of it joins at the share price of the round.
    function test_unreportedEntryJoinsWhole() public {
        _request(alice, 600e6, 0);
        _closeNextRound();
        Book memory v = vault.book();
        Book memory e = _entry();
        Round memory r = q.round(NEXT);

        _lighterStops();
        vault.startWindDown();

        uint256 shares = Math.mulDiv(r.entryValue, P.SHARE_PRICE_SCALE, r.sharePrice);
        r = q.round(NEXT);
        assertEq(uint8(r.phase), uint8(RoundPhase.Aborted));
        assertEq(r.sharesMinted, shares);
        assertEq(r.refundUsdg, 0);
        assertEq(r.refundAsset, 0);
        assertEq(vault.book().asset, v.asset + e.asset);
        assertEq(vault.balanceOf(address(q)), shares);
        (uint256 got, uint256 refundUsdg,) = q.claimEntry(1);
        assertEq(got, shares);
        assertEq(refundUsdg, 0);
    }

    /// @dev Nothing was filled: everything goes back. Money at Lighter waits in a ticket that is not asked
    /// for, because Lighter may have stopped.
    function test_reportedEntryWithoutShortGoesBack() public {
        _request(alice, 600e6, 0);
        _closeNextRound();
        vault.depositCollateral();
        uint256 atLighter = uint256(_entry().collateral);
        uint256 inVault = _entry().capitalCash;
        assertGt(atLighter, 0);
        assertGt(inVault, 0);
        vault.fillEntry(0, 0, true);
        uint256 tickets = vault.tickets();

        _lighterStops();
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), 0);
        vault.startWindDown();

        Round memory r = q.round(NEXT);
        assertEq(r.sharesMinted, 0);
        assertEq(r.refundUsdg, inVault + atLighter);
        assertEq(r.refundUsdgFunded, inVault);
        WithdrawalTicket memory t = vault.ticket(tickets + 1);
        assertEq(uint8(t.purpose), uint8(WithdrawalPurpose.EntryRefund));
        assertEq(t.ref, NEXT);
        assertEq(t.amount, atLighter);

        (, uint256 refundUsdg,) = q.claimEntry(1);
        assertEq(refundUsdg, Math.mulDiv(inVault, 600e6, r.entryValue));
        assertEq(usdg.balanceOf(alice), refundUsdg);
    }

    /// @dev The entry brings its parts in the proportions of the vault. The prices of the round only limit
    /// its shares, so that everyone else loses nothing at them.
    function test_reportedEntryJoinsWithoutPrice() public {
        _request(alice, 1000e6, 0);
        _closeNextRound();
        _execute(_allFilled(), PRICE, PRICE);
        _checkJoinWithoutPrice();
    }

    /// @dev An entry of the asset that was not sold brings more asset than its short needs. The rest goes
    /// back, and its shares follow the USDG it lacks.
    function test_assetBeyondThePartGoesBack() public {
        _request(alice, 0, 1e18);
        _closeNextRound();
        uint256 size = _command().size;
        vault.fillEntry(size, Math.mulDiv(size, PRICE, scale), true);
        _checkJoinWithoutPrice();
        assertGt(q.round(NEXT).refundAsset, 0);
    }

    function _checkJoinWithoutPrice() internal {
        Book memory v = vault.book();
        Book memory e = _entry();
        Round memory r = q.round(NEXT);
        uint256 supply = vault.effectiveSupply();
        (uint256 shares, uint256 refundAsset, uint256 refundUsdg) = _expected(v, e, r, supply);
        uint256 before = usdg.balanceOf(address(q));

        _lighterStops();
        vault.startWindDown();

        Round memory after_ = q.round(NEXT);
        assertEq(after_.sharesMinted, shares, "shares");
        assertEq(after_.refundAsset, refundAsset, "asset");
        assertEq(after_.refundUsdg, refundUsdg, "usdg");
        assertEq(after_.refundUsdgFunded, refundUsdg, "all of it in the vault");
        assertEq(usdg.balanceOf(address(q)) - before, refundUsdg);
        assertEq(asset.balanceOf(address(q)), refundAsset);
        assertEq(vault.book().asset, v.asset + e.asset - refundAsset);
        assertEq(vault.book().shortSize, v.shortSize + e.shortSize);
        // At the prices of the round the others lose nothing.
        uint256 asset_ = e.asset - refundAsset;
        int256 kept = _cash(e) - int256(refundUsdg);
        int256 value = int256(Math.mulDiv(asset_, r.assetPrice, scale)) + kept
            - int256(Math.mulDiv(e.shortSize, r.assetPrice, scale, Math.Rounding.Ceil));
        if (shares != 0) {
            assertLe(int256(Math.mulDiv(shares, r.sharePrice, P.SHARE_PRICE_SCALE)), value);
        }
    }

    function _expected(Book memory v, Book memory e, Round memory r, uint256 supply)
        internal
        view
        returns (uint256 shares, uint256 refundAsset, uint256 refundUsdg)
    {
        uint256 kv = uint256(_cash(v));
        uint256 needAsset = Math.mulDiv(e.shortSize, v.asset, v.shortSize, Math.Rounding.Ceil);
        uint256 needCash = Math.mulDiv(e.shortSize, kv, v.shortSize, Math.Rounding.Ceil);
        int256 cash = _cash(e);
        uint256 asset_ = Math.min(e.asset, needAsset);
        uint256 cashIn = cash > 0 ? Math.min(uint256(cash), needCash) : 0;
        shares = Math.min(
            Math.mulDiv(e.shortSize, supply, v.shortSize),
            Math.min(Math.mulDiv(supply, asset_, v.asset), Math.mulDiv(supply, cashIn, kv))
        );
        int256 value = int256(Math.mulDiv(asset_, r.assetPrice, scale)) + int256(cashIn)
            - int256(Math.mulDiv(e.shortSize, r.assetPrice, scale, Math.Rounding.Ceil));
        shares = value <= 0
            ? 0
            : Math.min(shares, Math.mulDiv(uint256(value), P.SHARE_PRICE_SCALE, r.sharePrice));
        refundAsset = e.asset - asset_;
        uint256 inVault = e.capitalCash + e.boxCash;
        uint256 over = cash > int256(cashIn) ? uint256(cash - int256(cashIn)) : 0;
        refundUsdg = Math.min(inVault > needCash ? inVault - needCash : 0, over);
    }

    /// @dev Both books of one round at once.
    function test_entriesAndExitsTogether() public {
        uint256 id = _requestExit(bob, 500e18);
        _request(alice, 600e6, 0);
        _closeNextRound();
        _lighterStops();
        vault.startWindDown();
        Round memory r = q.round(NEXT);
        assertEq(r.exitSharesReturned, 500e18);
        assertGt(r.sharesMinted, 0);
        vm.prank(bob);
        q.cancelExit(id);
        q.claimEntry(2);
        assertEq(vault.balanceOf(bob), 500e18);
        assertEq(vault.balanceOf(alice), r.sharesMinted);
    }
}
