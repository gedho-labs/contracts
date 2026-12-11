// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

contract SeriesSplitTest is SeriesSetup {
    // ---------------------------------------------------------------- result

    function test_split() public {
        _openAt(1.25e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.Split(1, alice, bob, 1000e18, 800e18);
        vm.prank(alice);
        assertEq(series.split(1000e18, bob), 800e18);

        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.balanceOf(bob), 1000e18);
        assertEq(yield.balanceOf(bob), 1000e18);
        assertEq(fix.balanceOf(alice), 0);
        assertEq(vault.balanceOf(alice), SHARES - 800e18);
        assertEq(vault.balanceOf(address(series)), 800e18);
        Series memory s = series.seriesInfo(1);
        assertEq(s.packs, 1000e18);
        assertEq(s.lockedShares, 800e18);
    }

    /// @dev 10,000 USD give 10,000 of each, whatever one share is worth.
    function test_packsOfTenThousandUsd() public {
        _openAt(1.6e18);
        assertEq(_split(alice, 10_000e18), 6250e18);
        (ISeriesToken fix,) = _tokens();
        assertEq(fix.balanceOf(alice), 10_000e18);
    }

    function test_laterSplitUsesTheSameShares() public {
        _openAt(1.25e18);
        _split(alice, 100e18);
        _setSharePrice(5e18);
        assertEq(_split(alice, 100e18), 80e18);
    }

    function test_splitOfAllShares() public {
        _openAt(1e18);
        _split(alice, SHARES);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.totalSupply(), SHARES + 20e18, "only moved");
    }

    function test_smallestSplit() public {
        _openAt(3e18);
        assertEq(_split(alice, 1), 1, "a whole share unit for a third");
    }

    function testFuzz_locksAtLeastThePacks(uint256 price, uint256[4] memory packs) public {
        Series memory s = _openAt(bound(price, 0.5e18, 3e18));
        uint256 total;
        uint256 locked;
        for (uint256 i; i < packs.length; ++i) {
            packs[i] = bound(packs[i], 1, 1000e18);
            uint256 expected = _roundedUp(s.sharesPerPack, packs[i]);
            assertEq(series.previewSplit(packs[i]), expected);
            assertEq(_split(alice, packs[i]), expected);
            total += packs[i];
            locked += expected;
        }
        s = series.seriesInfo(1);
        assertEq(s.packs, total);
        assertEq(s.lockedShares, locked);
        assertGe(locked * 1e18, s.sharesPerPack * total);
        assertLt(locked * 1e18, s.sharesPerPack * total + packs.length * 1e18);
        assertEq(vault.balanceOf(address(series)), locked);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.totalSupply(), total);
        assertEq(yield.totalSupply(), total);
    }

    // ---------------------------------------------------------------- conditions

    function test_needsASeries() public {
        vm.expectRevert(IGedhoSeries.NoSeries.selector);
        _split(alice, 1e18);
        vm.expectRevert(IGedhoSeries.NoSeries.selector);
        series.previewSplit(1e18);
    }

    function test_needsAnAmount() public {
        _openAt(1e18);
        vm.expectRevert(IGedhoSeries.ZeroAmount.selector);
        _split(alice, 0);
    }

    function test_needsAReceiver() public {
        _openAt(1e18);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0))
        );
        vm.prank(alice);
        series.split(1e18, address(0));
    }

    function test_endsAtMaturity() public {
        Series memory s = _openAt(1e18);
        vm.warp(s.maturity - 1);
        _split(alice, 1e18);
        vm.warp(s.maturity);
        vm.expectRevert(IGedhoSeries.SeriesMatured.selector);
        _split(alice, 1e18);
        series.setSettled(0, 0);
        vm.expectRevert(IGedhoSeries.SeriesMatured.selector);
        _split(alice, 1e18);
    }

    function test_endsInAWindDown() public {
        _openAt(1e18);
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.WindDown)
        );
        _split(alice, 1e18);
    }

    function test_needsTheShares() public {
        _openAt(1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, alice, SHARES, SHARES + 1
            )
        );
        _split(alice, SHARES + 1);
    }

    function test_needsTheAllowance() public {
        _openAt(1e18);
        vm.prank(alice);
        vault.transfer(bob, 10e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(series), 0, 1e18
            )
        );
        _split(bob, 1e18);
    }

    /// @dev Neither a hold, an emergency, a lost short, an open round, old reports, a dead Chainlink nor
    /// a stopped Lighter matter.
    function test_readsNoReportAndNoPrice() public {
        _openAt(1.25e18);
        _breakEverything();
        Status[3] memory others = [Status.Normal, Status.NoShort, Status.Emergency];
        for (uint256 i; i < others.length; ++i) {
            vault.setBaseStatus(others[i]);
            assertEq(_split(alice, 1000e18), 800e18);
        }
    }
}
