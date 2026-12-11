// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ISwapRouter02} from "../../src/interfaces/IUniswapV3.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice sellAfterTrigger(): which asset anyone may sell in each state, and what stops the sale.
contract VaultSellTest is VaultPositionSetup {
    function _silent(uint256 usd) internal {
        vm.warp(HOUR + 2 hours + 1);
        _move(usd);
    }

    function _sell() internal returns (uint256) {
        return vault.sellAfterTrigger(type(uint256).max, 0);
    }

    /// @dev A guard whose sale failed: what it wanted to sell is still there.
    function _guardWithoutSale() internal returns (uint256 id) {
        _silent(2200);
        vm.mockCallRevert(
            address(router), abi.encodeWithSelector(ISwapRouter02.exactInputSingle.selector), "no"
        );
        vault.guard(0);
        vm.clearMockedCalls();
        uint256[] memory open = vault.openCommands();
        return open[open.length - 1];
    }

    function _lostShort() internal {
        Book memory b = _book();
        b.shortSize = 0;
        b.shortNotional = 0;
        vault.setBook(b);
        vault.judge();
    }

    // ---------------------------------------------------------------- after a guard

    function test_sellsWhatAGuardCouldNotSell() public {
        uint256 id = _guardWithoutSale();
        Book memory before = _book();
        assertGt(before.assetToSell, 0);
        uint256 usdg = _sell();

        Book memory b = _book();
        assertEq(b.asset, before.asset - before.assetToSell);
        assertEq(b.assetToSell, 0);
        assertEq(b.capitalCash, usdg, "the money waits in the vault");
        Command memory c = vault.command(id);
        assertEq(c.assetTraded, before.assetToSell, "the sale counts for the guard");
        assertEq(c.usdgTraded, usdg);
        assertEq(vault.holdReasons(), HoldReason.GUARD, "the hold ends with the command");
    }

    function test_sellsAGuardInParts() public {
        _guardWithoutSale();
        uint256 limit = _book().assetToSell;
        vault.sellAfterTrigger(limit / 4, 0);
        assertEq(_book().assetToSell, limit - limit / 4);
        _sell();
        assertEq(_book().assetToSell, 0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        _sell();
    }

    function test_sellsTheAssetOfEveryBookOfAGuard() public {
        Book memory e;
        e.asset = 1e18;
        e.shortSize = 1e18;
        e.shortNotional = int256(1600e6);
        e.collateral = 1600e6;
        Book memory none;
        vault.setRoundBooks(e, none, 0);
        deal(address(asset), address(vault), _book().asset + e.asset);
        _guardWithoutSale();
        (Book memory e1,) = vault.roundBooks();
        assertGt(e1.assetToSell, 0);
        _sell();
        (Book memory e2,) = vault.roundBooks();
        assertEq(e2.assetToSell, 0);
        assertEq(e2.asset, e1.asset - e1.assetToSell);
        assertGt(e2.capitalCash, 0);
        assertEq(_book().assetToSell, 0);
    }

    /// @dev The cost of the sale counts for the vault only.
    function test_theCostOfAGuardSaleIsForTheVault() public {
        uint256 id = _guardWithoutSale();
        _sell();
        assertGt(vault.command(id).cost, 0, "the pool pays less than Chainlink");
    }

    // ---------------------------------------------------------------- emergency

    function test_sellsAllTheAssetAfterAnEmergencyExit() public {
        _silent(2400);
        vm.mockCallRevert(
            address(router), abi.encodeWithSelector(ISwapRouter02.exactInputSingle.selector), "no"
        );
        vault.emergencyExit();
        vm.clearMockedCalls();
        Book memory before = _book();
        _sell();
        assertEq(_book().asset, 0);
        assertEq(asset.balanceOf(address(vault)), 0);
        assertGt(_book().capitalCash, before.capitalCash);
    }

    function test_sellsAllTheAssetInAnEmergency() public {
        vm.prank(admin);
        vault.closeAll();
        _sell();
        assertEq(_book().asset, 0);
    }

    // ---------------------------------------------------------------- a short that was lost

    function test_sellsAfterHalfAnHourWithoutShort() public {
        _lostShort();
        assertEq(uint256(vault.baseStatus()), uint256(Status.NoShort));
        assertEq(vault.lostShortAt(), vm.getBlockTimestamp());
        vm.warp(vault.lostShortAt() + 30 minutes - 1);
        _setPrice(160_000);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        _sell();
        vm.warp(vault.lostShortAt() + 30 minutes);
        _setPrice(160_000);
        _sell();
        assertEq(_book().asset, 0);
        assertEq(vault.lostShortAt(), 0);
    }

    function test_noSaleWhileTheOperatorReopens() public {
        _lostShort();
        vm.warp(vault.lostShortAt() + 10 minutes);
        _setPrice(160_000);
        uint256 id = _reopen();
        vm.warp(vault.lostShortAt() + 30 minutes);
        _setPrice(160_000);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        _sell();
    }

    // ---------------------------------------------------------------- a difference of asset and short

    function test_sellsTheExcessAssetAfterHalfAnHour() public {
        _unbalanced();
        uint256 since = vault.positionHeldSince();
        vm.warp(since + 30 minutes - 1);
        _setPrice(160_000);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        _sell();
        vm.warp(since + 30 minutes);
        _setPrice(160_000);
        Book memory before = _book();
        _sell();
        Book memory b = _book();
        assertEq(b.asset, b.shortSize, "only what has no short");
        assertEq(before.asset - b.asset, GAP);
        assertEq(vault.holdReasons(), 0);
        assertGt(b.capitalCash, 0);
    }

    function test_theCostOfASaleWithoutACommandLowersTheIndex() public {
        _unbalanced();
        vm.warp(vault.positionHeldSince() + 30 minutes);
        _setPrice(160_000);
        int256 index = vault.fundingIndex();
        _sell();
        assertLt(vault.fundingIndex(), index);
    }

    function test_theSaleIsCutByTheLimitAndByTheLeastMoney() public {
        _unbalanced();
        vm.warp(vault.positionHeldSince() + 30 minutes);
        _setPrice(160_000);
        Book memory before = _book();
        vault.sellAfterTrigger(GAP / 4, 0);
        assertEq(before.asset - _book().asset, GAP / 4);
        vm.expectRevert();
        vault.sellAfterTrigger(GAP / 4, type(uint256).max);
    }

    /// @dev An alignment that the operator began in time is ended by the sale, so that the asset is not
    /// sold twice.
    function test_aSaleEndsTheAlignmentOfTheOperator() public {
        _unbalanced();
        vm.warp(vault.positionHeldSince() + 29 minutes);
        _setPrice(160_000);
        uint256 id = _align();
        vm.warp(vault.positionHeldSince() + 30 minutes);
        _setPrice(160_000);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());
        vm.expectEmit(address(vault));
        emit IVaultEvents.CommandCut(id, uint64(vm.getBlockTimestamp()));
        _sell();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
    }

    function test_noSaleWhileTheAlignmentOfTheOperatorMayStillRun() public {
        _unbalanced();
        uint256 id = _align();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        _sell();
    }

    /// @dev A protection cut the alignment, and its report may never come: the sale does not wait for it.
    function test_aProtectionSaleDoesNotWaitForAnAlignmentOfTheOperator() public {
        Book memory b = _book();
        b.asset -= GAP + lot / 2;
        vault.setBook(b);
        deal(address(asset), address(vault), b.asset);
        vault.judge();
        uint256 id = _align();
        assertGt(vault.command(id).size, 0, "an order that only a report can end");

        vm.prank(admin);
        vault.closeAll();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        _sell();
        assertEq(_book().asset, 0);
    }

    function test_aGuardSaleDoesNotWaitForAnAlignmentOfTheOperator() public {
        // The price of 30 minutes before the guard, and an alignment that is still within its time.
        _setPrice(198_500);
        (uint80 earlier,,,,) = feed.latestRoundData();
        vm.warp(HOUR + 30 minutes);
        Book memory b = _book();
        b.asset -= GAP + lot / 2;
        vault.setBook(b);
        deal(address(asset), address(vault), b.asset);
        vault.judge();
        vm.warp(HOUR + 31 minutes);
        uint256 id = _align();
        pool.setPrice(2177e8);
        vm.warp(HOUR + 44 minutes);
        _setPrice(217_700);
        vm.warp(HOUR + 45 minutes);
        assertGt(vault.command(id).deadline, vm.getBlockTimestamp());

        vm.mockCallRevert(
            address(router), abi.encodeWithSelector(ISwapRouter02.exactInputSingle.selector), "no"
        );
        vault.guard(earlier);
        vm.clearMockedCalls();
        assertEq(vault.command(id).deadline, vm.getBlockTimestamp());
        assertGt(_book().assetToSell, 0);
        _sell();
        assertEq(_book().assetToSell, 0);
    }

    function test_noSaleWhileAnAlignmentOfTheContractIsOpen() public {
        _unbalanced();
        vm.warp(vault.positionHeldSince() + 30 minutes);
        _setPrice(160_000);
        Command memory c;
        c.kind = CommandKind.Align;
        c.sentByContract = true;
        c.issuedAt = uint64(vm.getBlockTimestamp());
        c.size = lot;
        uint256 id = vault.issueCommand(c);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandOpen.selector, id));
        _sell();
    }

    // ---------------------------------------------------------------- always

    function test_nothingToSellInANormalVault() public {
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        _sell();
    }

    function test_theSaleNeedsAPriceThatThePoolConfirms() public {
        _lostShort();
        vm.warp(vault.lostShortAt() + 30 minutes);
        _setPrice(160_000);
        pool.setPrice(1500e8);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _setPrice(160_000);
        vm.expectPartialRevert(IVaultErrors.PriceDeviates.selector);
        _sell();
    }

    function test_theSaleRunsDuringAPause() public {
        _lostShort();
        vm.warp(vault.lostShortAt() + 30 minutes);
        _setPrice(160_000);
        vm.prank(guardian);
        control.pause();
        _sell();
        assertEq(_book().asset, 0);
    }

    function test_noSaleInAWindDown() public {
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        _sell();
    }
}
