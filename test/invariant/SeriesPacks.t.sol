// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "../series/SeriesSetup.sol";
import {SeriesHandler} from "./SeriesHandler.sol";

contract SeriesPacksInvariantTest is SeriesSetup {
    SeriesHandler internal handler;
    uint256 internal supply;

    function setUp() public override {
        super.setUp();
        address[] memory owners = new address[](3);
        (owners[0], owners[1], owners[2]) = (alice, bob, makeAddr("gedho.erin"));
        for (uint256 i = 1; i < owners.length; ++i) {
            vm.prank(alice);
            vault.transfer(owners[i], 2000e18);
            vm.prank(owners[i]);
            vault.approve(address(series), type(uint256).max);
        }
        supply = vault.totalSupply();
        _openAt(1.073e18);

        handler = new SeriesHandler(vault, series, oracle, owners);
        targetContract(address(handler));
    }

    /// @dev The actions of the random order take effect.
    function test_actionsTakeEffect() public {
        handler.split(0, 1, 100e18 + 1);
        handler.split(2, 2, 400);
        handler.moveFix(1, 2, 10e18);
        handler.moveYield(1, 2, 10e18);
        handler.merge(2, 0, 10e18 + 1);
        handler.give(1, 0, 5);
        handler.give(1, 1, 5);
        handler.give(1, 2, 5);
        handler.movePrice(15_000e18 + 1);
        handler.changeStatus(uint8(Status.NoShort), true);
        handler.wait(15 days);
        handler.nextSeries();
        assertEq(handler.done("settlement"), 0, "not before its end");
        handler.wait(15 days);
        handler.split(0, 0, 5);
        handler.merge(1, 0, 5);
        handler.nextSeries();
        handler.merge(1, 0, 5);
        handler.nextSeries();
        handler.split(0, 0, 3e18 + 1);
        for (uint256 i; i < 3; ++i) {
            handler.changeStatus(uint8(Status.WindDown), false);
        }
        handler.split(0, 0, 5);
        handler.merge(0, 0, 1e18 + 1);

        assertEq(handler.done("split"), 3);
        assertEq(handler.done("refused split"), 2);
        assertEq(handler.done("merge"), 3);
        assertEq(handler.done("merge after the end"), 1);
        assertEq(handler.done("refused merge"), 1);
        assertEq(handler.done("gift"), 3);
        assertEq(handler.gifts(), 5);
        assertEq(handler.done("series"), 1);
        assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
        assertEq(handler.steps(1), 4);
        assertEq(handler.steps(2), 2);
    }

    /// @dev As many Fix as Yield as packs while the series runs.
    function invariant_sameNumberOfFixAndYield() public view {
        Series memory s = series.seriesInfo(series.currentSeries());
        if (s.settled) return;
        assertEq(ISeriesToken(s.fix).totalSupply(), s.packs);
        assertEq(ISeriesToken(s.yield).totalSupply(), s.packs);
    }

    /// @dev Not less than the packs need, and at most one unit more for each step.
    function invariant_lockedSharesCoverThePacks() public view {
        uint256 id = series.currentSeries();
        Series memory s = series.seriesInfo(id);
        if (s.settled) return;
        uint256 locked = s.lockedShares * 1e18;
        uint256 needed = s.sharesPerPack * s.packs;
        assertGe(locked, needed);
        assertLe(locked, needed + handler.steps(id) * 1e18);
    }

    /// @dev Exactly what is locked and what was given.
    function invariant_seriesHoldsItsShares() public view {
        uint256 expected = handler.gifts();
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            expected += series.seriesInfo(id).lockedShares;
        }
        assertEq(vault.balanceOf(address(series)), expected);
    }

    /// @dev What was locked at settlement stays for the owners of that series.
    function invariant_oldSeriesStayAsTheyWere() public view {
        for (uint256 id = series.currentSeries() - 1; id > 0; --id) {
            assertEq(series.seriesInfo(id).lockedShares, handler.lockedAtSettlement(id));
        }
    }

    function invariant_sharesOnlyMove() public view {
        assertEq(vault.totalSupply(), supply);
        uint256 total = vault.balanceOf(address(series)) + 20e18;
        for (uint256 i; i < handler.ownerCount(); ++i) {
            total += vault.balanceOf(handler.owners(i));
        }
        assertEq(total, supply);
    }

    /// @dev All pairs of a running series can be joined at the end, whatever happened.
    function afterInvariant() public {
        Series memory s = series.seriesInfo(series.currentSeries());
        if (s.settled) return;
        for (uint256 i; i < handler.ownerCount(); ++i) {
            address owner = handler.owners(i);
            uint256 fix = ISeriesToken(s.fix).balanceOf(owner);
            uint256 yield = ISeriesToken(s.yield).balanceOf(owner);
            if (fix != 0 && yield != 0) _merge(owner, fix < yield ? fix : yield);
        }
        invariant_sameNumberOfFixAndYield();
        invariant_seriesHoldsItsShares();
    }
}
