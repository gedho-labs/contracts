// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

contract SeriesMergeTest is SeriesSetup {
    // ---------------------------------------------------------------- result

    function test_merge() public {
        _openAt(1.25e18);
        _split(alice, 1000e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.Merged(1, alice, bob, 400e18, 320e18);
        vm.prank(alice);
        assertEq(series.merge(400e18, bob), 320e18);

        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.balanceOf(alice), 600e18);
        assertEq(yield.balanceOf(alice), 600e18);
        assertEq(vault.balanceOf(bob), 320e18);
        assertEq(vault.balanceOf(address(series)), 480e18);
        Series memory s = series.seriesInfo(1);
        assertEq(s.packs, 600e18);
        assertEq(s.lockedShares, 480e18);
    }

    function test_everythingComesBack() public {
        _openAt(1.6e18);
        _split(alice, 10_000e18);
        assertEq(_merge(alice, 10_000e18), 6250e18);
        assertEq(vault.balanceOf(alice), SHARES);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.totalSupply(), 0);
        assertEq(yield.totalSupply(), 0);
        assertEq(series.seriesInfo(1).lockedShares, 0);
    }

    /// @dev Fix and Yield from different owners make a pack.
    function test_anyPairMerges() public {
        _openAt(1.25e18);
        _split(alice, 1000e18);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        vm.startPrank(alice);
        fix.transfer(bob, 100e18);
        yield.transfer(bob, 100e18);
        vm.stopPrank();
        assertEq(_merge(bob, 100e18), 80e18);
        assertEq(vault.balanceOf(bob), 80e18);
    }

    /// @dev Many small steps never return more than was locked, and leave at most one unit each.
    function testFuzz_roundingStaysLocked(uint256 price, uint256 packs, uint256[4] memory parts)
        public
    {
        Series memory s = _openAt(bound(price, 0.5e18, 3e18));
        packs = bound(packs, 4, 4000e18);
        uint256 locked = _split(alice, packs);
        uint256 left = packs;
        for (uint256 i; i < parts.length; ++i) {
            parts[i] = i == 3 ? left : bound(parts[i], 1, left - (3 - i));
            uint256 expected = s.sharesPerPack * parts[i] / 1e18;
            assertEq(series.previewMerge(parts[i]), expected);
            assertEq(_merge(alice, parts[i]), expected);
            left -= parts[i];
            locked -= expected;
            assertEq(series.seriesInfo(1).lockedShares, locked);
            assertGe(locked * 1e18, s.sharesPerPack * left);
        }
        assertLe(locked, 5);
        assertEq(vault.balanceOf(address(series)), locked);
        assertEq(vault.balanceOf(alice), SHARES - locked);
    }

    /// @dev A merge is never worth more than the split, and never takes a whole unit more than rounding.
    function testFuzz_splitAndMergeNeverPay(uint256 price, uint256 packs) public {
        _openAt(bound(price, 0.5e18, 3e18));
        packs = bound(packs, 1, 5000e18);
        uint256 locked = _split(alice, packs);
        uint256 returned = _merge(alice, packs);
        assertLe(returned, locked);
        assertLe(locked - returned, 1);
    }

    function test_smallestMerge() public {
        _openAt(3e18);
        _split(alice, 10);
        assertEq(_merge(alice, 1), 0, "a third of a share unit");
        assertEq(series.seriesInfo(1).packs, 9);
    }

    // ---------------------------------------------------------------- never stopped

    function test_afterMaturityUntilSettlement() public {
        Series memory s = _openAt(1.25e18);
        _split(alice, 1000e18);
        vm.warp(s.maturity + 365 days);
        assertEq(_merge(alice, 1000e18), 800e18);
    }

    /// @dev Neither the status nor Lighter, reports, prices or Admin matter.
    function test_inEveryStatus() public {
        _openAt(1.25e18);
        _split(alice, 5000e18);
        _breakEverything();
        vm.mockCallRevert(
            address(control), abi.encodeWithSelector(control.admin.selector), bytes("broken")
        );
        for (uint256 i; i <= uint256(type(Status).max); ++i) {
            vault.setBaseStatus(Status(i));
            assertEq(_merge(alice, 1000e18), 800e18);
        }
    }

    function test_whileNothingElseAnswers() public {
        _openAt(1.25e18);
        _split(alice, 1000e18);
        vm.mockCallRevert(
            address(vault), abi.encodeWithSelector(vault.baseStatus.selector), bytes("broken")
        );
        _breakEverything();
        assertEq(_merge(alice, 1000e18), 800e18);
    }

    /// @dev Tokens sent here by others change nothing.
    function test_giftsDoNotCount() public {
        _openAt(1.25e18);
        _split(alice, 1000e18);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        vm.startPrank(alice);
        vault.transfer(address(series), 500e18);
        fix.transfer(address(series), 100e18);
        yield.transfer(address(series), 50e18);
        vm.stopPrank();
        assertEq(series.seriesInfo(1).lockedShares, 800e18);
        assertEq(_merge(alice, 900e18), 720e18);
        assertEq(series.seriesInfo(1).packs, 100e18);
        assertEq(series.seriesInfo(1).lockedShares, 80e18);
    }

    // ---------------------------------------------------------------- conditions

    function test_needsASeries() public {
        vm.expectRevert(IGedhoSeries.NoSeries.selector);
        _merge(alice, 1e18);
        vm.expectRevert(IGedhoSeries.NoSeries.selector);
        series.previewMerge(1e18);
    }

    function test_needsAnAmount() public {
        _openAt(1e18);
        vm.expectRevert(IGedhoSeries.ZeroAmount.selector);
        _merge(alice, 0);
    }

    function test_needsAReceiver() public {
        _openAt(1e18);
        _split(alice, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0))
        );
        vm.prank(alice);
        series.merge(1e18, address(0));
    }

    function test_endsAtSettlement() public {
        Series memory s = _openAt(1e18);
        _split(alice, 1e18);
        _mature();
        series.settle();
        vm.expectRevert(IGedhoSeries.AlreadySettled.selector);
        _merge(alice, 1e18);
        vm.warp(s.maturity + 10 days);
        vm.expectRevert(IGedhoSeries.AlreadySettled.selector);
        _merge(alice, 1e18);
    }

    function test_needsBothTokens() public {
        _openAt(1e18);
        _split(alice, 10e18);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        vm.startPrank(alice);
        fix.transfer(bob, 4e18);
        yield.transfer(bob, 3e18);
        vm.stopPrank();
        _expectInsufficient(bob, 3e18, 4e18);
        _merge(bob, 4e18);
        _expectInsufficient(alice, 6e18, 7e18);
        _merge(alice, 7e18);
    }

    function test_notMoreThanAllPacks() public {
        _openAt(1e18);
        _split(alice, 10e18);
        _expectInsufficient(alice, 10e18, 10e18 + 1);
        _merge(alice, 10e18 + 1);
    }

    /// @dev Fix and Yield of another series are not burned.
    function test_tokensOfAnOldSeriesDoNotMerge() public {
        Series memory s = _openAt(1e18);
        _split(alice, 10e18);
        _mature();
        series.settle();
        vault.setReadyForSeries(true);
        series.openSeries();
        _split(alice, 1e18);
        _expectInsufficient(alice, 1e18, 10e18);
        _merge(alice, 10e18);
        _merge(alice, 1e18);
        assertEq(ISeriesToken(s.fix).totalSupply(), 10e18);
        assertEq(series.seriesInfo(1).lockedShares, 10e18);
    }

    function _expectInsufficient(address owner, uint256 balance, uint256 needed) private {
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, owner, balance, needed
            )
        );
    }
}
