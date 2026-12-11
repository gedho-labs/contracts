// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {HoldReason, Round, Status} from "../../src/types/GedhoTypes.sol";
import {SystemChecks} from "./SystemChecks.sol";

/// @notice Rounds through the deployed contracts in the cases that random orders found.
contract SystemRoundsTest is SystemChecks {
    /// @dev Lighter takes part of the short to pay for someone else. The vault keeps a little more asset
    /// than short, within the tolerance, and a large entry joins with the same proportion.
    function _vaultWithMoreAssetThanShort() internal {
        handler.hour(0, 0);
        handler.enter(1, 1000e6);
        handler.hour(0, 0);
        handler.runRound(100);
        handler.claimAll();
        assertGt(vault.balanceOf(handler.users(1)), 0, "shares");
        lighter.deleverage(vault.lighterAccount(), 40, handler.price());
        assertTrue(handler.report(), "report");
        assertEq(uint8(vault.status()), uint8(Status.Normal), "status");
        assertGt(vault.book().asset, vault.book().shortSize, "asset above the short");
    }

    /// @dev Both books join the vault before its position is judged, so an exit in the same round as an
    /// entry does not find the vault held by the entry.
    function test_entryAndExitOfOneRoundAfterTheVaultShrank() public {
        _vaultWithMoreAssetThanShort();
        handler.hour(0, 0);
        handler.enter(0, 20_000e6);
        handler.leave(1, 50);
        handler.hour(0, 0);
        handler.runRound(100);
        handler.finishRound();
        assertEq(queue.openRound(), 0, "round final");
        assertEq(handler.failures(), 0, "failures");
        // The gap of both books is judged once, after the round.
        assertEq(uint8(vault.status()), uint8(Status.Held), "held");
        assertEq(vault.holdReasons(), HoldReason.POSITION, "position");
        assertEq(vault.positionHeldSince(), vm.getBlockTimestamp(), "since the round");

        // An alignment repairs the position, and the next round runs.
        handler.position(1, 100);
        assertEq(uint8(vault.status()), uint8(Status.Normal), "aligned");
        handler.hour(0, 0);
        handler.enter(2, 1000e6);
        handler.hour(0, 0);
        handler.runRound(100);
        assertEq(queue.openRound(), 0, "next round final");
        assertEq(handler.done("round final") + handler.done("late round final"), 3, "rounds");
    }

    /// @dev When the pool is too thin for the asset of a large entry, the entry joins without it after
    /// the patience, the vault holds less asset per short, and the asset the exit kept for its short is
    /// above what it needs. The round waits until the pool takes trades again.
    function test_exitWaitsForThePoolAfterAnEntryWithoutAsset() public {
        handler.hour(0, 0);
        handler.enter(1, 1000e6);
        handler.hour(0, 0);
        handler.runRound(100);
        handler.claimAll();
        handler.hour(0, 0);
        handler.enter(0, 20_000e6);
        handler.leave(1, 50);
        handler.hour(0, 0);

        uint64 at = uint64(vm.getBlockTimestamp());
        vm.warp(at + 10 minutes);
        queue.closeRound();
        Round memory r = queue.round(at);
        vault.depositCollateral();
        lighter.processAll();
        handler.trade(r.entryCommandId, type(uint256).max);
        handler.trade(r.exitCommandId, vault.command(r.exitCommandId).size / 2 / 1e14);
        handler.stop(r.entryCommandId);
        handler.stop(r.exitCommandId);
        assertTrue(handler.report(), "report");
        assertGt(handler.swapAsAnyone(r.exitCommandId), 0, "exit sold");

        uint128 depth = pool.liquidity();
        pool.setLiquidity(1e9);
        handler.advance(vault.command(r.entryCommandId).deadline + P.ENTRY_ASSET_PATIENCE + 1);
        vm.expectPartialRevert(IVaultErrors.AssetTradeIncomplete.selector);
        queue.finalizeRound();

        pool.setLiquidity(depth);
        assertGt(handler.swapAsAnyone(r.entryCommandId), 0, "entry bought");
        queue.finalizeRound();
        assertEq(queue.openRound(), 0, "round final");
    }
}
