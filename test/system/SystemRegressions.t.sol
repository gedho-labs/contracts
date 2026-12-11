// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Book} from "../../src/types/GedhoTypes.sol";
import {SystemChecks} from "./SystemChecks.sol";

/// @notice Orders that the random runs of the system once found broken, kept as fixed cases.
contract SystemRegressionsTest is SystemChecks {
    /// @dev A rise of 55% liquidates the whole short on the way. The liquidation is reported, so an
    /// adjustment afterwards does not close a short that Lighter no longer has.
    function test_aRiseThatLiquidatesTheWholeShortIsReported() public {
        assertGt(vault.book().shortSize, 0, "short before");
        handler.spike(4, 8, 1_601_000_000);
        assertEq(vault.book().shortSize, 0, "liquidation reported");
        assertGt(vault.lostShortAt(), 0, "short lost");
        handler.position(210, 8e15);
    }

    /// @dev A round waits with its order reported but its asset not bought yet. Then the price rises
    /// 30%, Chainlink leaves the ten-minute average of the pool, and the vault refuses to swap until
    /// the pool follows. Finishing the round waits instead of failing.
    function test_aRoundWaitsWhileChainlinkLeavesThePool() public {
        handler.enter(0, 5000e6);
        handler.wait(1, 0);
        uint64 at = uint64(block.timestamp / 1 hours * 1 hours);
        vm.warp(at + 10 minutes);
        queue.closeRound();
        uint256 entry = queue.round(at).entryCommandId;
        handler.trade(entry, vault.command(entry).size / market.shortLot());
        handler.stop(entry);
        assertTrue(handler.report(), "round reported");

        handler.spike(3000, 4, 1);
        handler.finishRound();
        assertEq(queue.openRound(), at, "round waits");
    }

    /// @dev The exit closes two lots and sells their asset. The entry of the same round lacks a little
    /// less than a lot, which the vault would ignore, but joining without it lowers the asset per short
    /// and leaves the large exit with more than a lot to sell. Anyone buys that last part first.
    function test_anEntryBuysLessThanALotSoTheExitCanFinish() public {
        _roundWithASmallEntryAndALargeExit(2);
    }

    /// @dev The exit closes one lot, so the asset it has to sell is a little less than a lot. The entry
    /// joining moves it over a lot unless anyone sells it first.
    function test_anExitSellsLessThanALotSoItCanFinish() public {
        _roundWithASmallEntryAndALargeExit(1);
    }

    /// @dev Nine tenths of the vault leave while a small entry joins with a short of one lot.
    function _roundWithASmallEntryAndALargeExit(uint256 exitLots) private {
        handler.enter(0, 20_000e6);
        handler.wait(1, 0);
        handler.runRound(100);
        handler.claimAll();
        handler.leave(0, 90);
        handler.enter(1, 50e6);
        handler.wait(1, 0);
        uint64 at = uint64(block.timestamp / 1 hours * 1 hours);
        vm.warp(at + 10 minutes);
        queue.closeRound();
        uint256 entry = queue.round(at).entryCommandId;
        uint256 exit = queue.round(at).exitCommandId;
        handler.trade(entry, 1);
        handler.stop(entry);
        handler.trade(exit, exitLots);
        handler.stop(exit);
        assertTrue(handler.report(), "round reported");
        (Book memory e, Book memory l) = vault.roundBooks();
        assertEq(e.shortSize, market.shortLot(), "entry short");
        assertGt(l.shortSize, vault.book().shortSize, "exit larger than the vault");

        handler.wait(3, 0);
        handler.finishRound();
        assertEq(queue.openRound(), 0, "round final");
        assertEq(handler.failures(), 0, "failures");
    }
}
