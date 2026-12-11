// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Claims of a settled series: 40 USD for 10,000 Yield, and 9,960.16 FV for 10,000 Fix.
contract SeriesRedeemTest is SeriesSetup {
    ISeriesToken internal fix;
    ISeriesToken internal yield;
    uint256 internal fixShares;

    function setUp() public override {
        super.setUp();
        _openAt(1e18);
        _split(alice, 10_000e18);
        (fix, yield) = _tokens();
        _setMoney(10_020e6, 40.08e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        vm.prank(alice);
        yield.transfer(bob, 2500e18);
    }

    function _settle() private {
        series.settle();
        fixShares = series.seriesInfo(1).fixShares;
    }

    function _redeemYield(address from, uint256 amount) private returns (uint256) {
        vm.prank(from);
        return series.redeemYield(1, amount, from);
    }

    function _redeemFix(address from, uint256 amount) private returns (uint256) {
        vm.prank(from);
        return series.redeemFix(1, amount, from);
    }

    // ---------------------------------------------------------------- result

    function test_yieldBecomesUsdg() public {
        _settle();
        vm.expectEmit(address(yield));
        emit IERC20.Transfer(bob, address(0), 1000e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.YieldRedeemed(1, bob, stranger, 1000e18, 4e6);
        vm.prank(bob);
        assertEq(series.redeemYield(1, 1000e18, stranger), 4e6);
        assertEq(usdg.balanceOf(stranger), 4e6);
        assertEq(yield.balanceOf(bob), 1500e18);
        assertEq(yield.totalSupply(), 9000e18);
        assertEq(fix.totalSupply(), 10_000e18);

        assertEq(_redeemYield(bob, 1500e18), 6e6);
        assertEq(_redeemYield(alice, 7500e18), 30e6);
        assertEq(usdg.balanceOf(address(series)), 0);
    }

    function test_fixBecomesShares() public {
        _settle();
        uint256 expected = fixShares / 4;
        vm.expectEmit(address(fix));
        emit IERC20.Transfer(alice, address(0), 2500e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.FixRedeemed(1, alice, bob, 2500e18, expected);
        vm.prank(alice);
        assertEq(series.redeemFix(1, 2500e18, bob), expected);
        assertEq(vault.balanceOf(bob), expected);
        assertEq(fix.balanceOf(alice), 7500e18);
        assertEq(yield.totalSupply(), 10_000e18);
        Series memory s = series.seriesInfo(1);
        assertEq(s.lockedShares, fixShares - expected);
        assertEq(s.fixShares, fixShares, "for all Fix of the series");
        assertEq(s.packsAtSettlement, 10_000e18);

        assertEq(_redeemFix(alice, 7500e18), fixShares - expected);
        assertEq(series.seriesInfo(1).lockedShares, 0);
        assertEq(vault.balanceOf(address(series)), 0);
    }

    /// @dev Yield of somebody else does not matter for Fix, and the other way around.
    function test_eachTokenAlone() public {
        _settle();
        assertEq(_redeemYield(bob, 2500e18), 10e6);
        assertEq(fix.balanceOf(bob), 0);
        assertEq(_redeemFix(alice, 10_000e18), fixShares);
    }

    function test_yieldWithoutFunding() public {
        vault.setFundingIndex(-1);
        _settle();
        assertEq(_redeemYield(bob, 2500e18), 0);
        assertEq(yield.balanceOf(bob), 0);
        assertEq(_redeemFix(alice, 10_000e18), 10_000e18);
    }

    function test_fixOfAVaultThatLostAll() public {
        _setMoney(-39.078e6, 40.08e6, 0);
        _settle();
        assertEq(_redeemFix(alice, 10_000e18), 0);
        assertEq(_redeemYield(alice, 7500e18), 0.75e6);
        assertEq(_redeemYield(bob, 2500e18), 0.25e6);
    }

    // ---------------------------------------------------------------- no time limit

    function test_yearsLater() public {
        _settle();
        _breakEverything();
        vm.warp(vm.getBlockTimestamp() + 50 * 365 days);
        assertEq(_redeemYield(bob, 2500e18), 10e6);
        assertEq(_redeemFix(alice, 10_000e18), fixShares);
    }

    /// @dev Neither a hold nor Admin nor a wind-down stops a claim.
    function test_inEveryStatus() public {
        _settle();
        for (uint256 i; i <= uint256(type(Status).max); ++i) {
            vault.setBaseStatus(Status(i));
            assertEq(_redeemYield(bob, 100e18), 0.4e6);
            assertEq(_redeemFix(alice, 100e18), fixShares / 100);
        }
    }

    /// @dev Later series and their money change nothing.
    function test_afterLaterSeries() public {
        _settle();
        for (uint256 i; i < 3; ++i) {
            vault.setReadyForSeries(true);
            vault.setBaseStatus(Status.Normal);
            _setMoney(20_000e6, 0, 0);
            _open();
            vault.mint(alice, 100e18);
            _split(alice, 50e18);
            vault.setFundingIndex(vault.fundingIndex() + 0.01e18);
            _setMoney(20_000e6, 200e6, 0);
            _mature();
            series.settle();
            assertGt(series.seriesInfo(i + 2).yieldUsdg, 0);
        }
        assertEq(_redeemYield(bob, 2500e18), 10e6);
        assertEq(_redeemYield(alice, 7500e18), 30e6);
        assertEq(_redeemFix(alice, 10_000e18), fixShares);
        uint256 left;
        for (uint256 id = 2; id <= 4; ++id) {
            left += series.seriesInfo(id).yieldUsdg;
        }
        assertEq(usdg.balanceOf(address(series)), left);
    }

    /// @dev Money that others send here is for nobody.
    function test_giftsDoNotCount() public {
        _settle();
        usdg.mint(address(series), 1000e6);
        vault.mint(address(series), 1000e18);
        assertEq(_redeemYield(bob, 2500e18), 10e6);
        assertEq(_redeemFix(alice, 10_000e18), fixShares);
        assertEq(vault.balanceOf(address(series)), 1000e18);
    }

    // ---------------------------------------------------------------- waiting for the money

    function test_yieldWaitsForAllOfIt() public {
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        _settle();
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.YieldNotFunded.selector, 15e6));
        _redeemYield(bob, 1);
        usdg.mint(address(vault), 15e6 - 1);
        vault.collect();
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.YieldNotFunded.selector, 1));
        _redeemYield(bob, 2500e18);
        usdg.mint(address(vault), 1);
        vault.collect();
        assertEq(_redeemYield(bob, 2500e18), 10e6);
    }

    function test_fixDoesNotWait() public {
        _setMoney(10_020e6, 40.08e6, 40.08e6);
        _settle();
        assertEq(_redeemFix(alice, 10_000e18), fixShares);
    }

    /// @dev USDG that was sent here by others does not stand for the missing part.
    function test_giftDoesNotFund() public {
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        _settle();
        usdg.mint(address(series), 15e6);
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.YieldNotFunded.selector, 15e6));
        _redeemYield(bob, 2500e18);
    }

    // ---------------------------------------------------------------- rounding

    /// @dev Never more than what is there, whatever the parts.
    function testFuzz_partsAreRoundedDown(uint256 packs, int256 index, uint256[5] memory parts)
        public
    {
        packs = bound(packs, 5, 10_000e18 - 1);
        vm.prank(bob);
        yield.transfer(alice, 2500e18);
        _merge(alice, 10_000e18 - packs);
        index = bound(index, -0.001e18, 0.004e18);
        vault.setFundingIndex(index);
        _settle();
        uint256 total = series.seriesInfo(1).yieldUsdg;

        uint256 left = packs;
        uint256 paid;
        uint256 shares;
        for (uint256 i; i < parts.length; ++i) {
            uint256 part = i == 4 ? left : bound(parts[i], 1, left - (4 - i));
            left -= part;
            uint256 got = _redeemYield(alice, part);
            assertEq(got, total * part / packs);
            paid += got;
            got = _redeemFix(alice, part);
            assertEq(got, fixShares * part / packs);
            shares += got;
        }
        assertLe(paid, total);
        assertLe(total - paid, 4);
        assertLe(shares, fixShares);
        assertLe(fixShares - shares, 4);
        assertEq(usdg.balanceOf(address(series)), total - paid);
        assertEq(vault.balanceOf(address(series)), fixShares - shares);
        assertEq(series.seriesInfo(1).lockedShares, fixShares - shares);
    }

    function test_smallestParts() public {
        _settle();
        assertEq(_redeemYield(bob, 1), 0);
        assertEq(_redeemFix(alice, 1), 0);
    }

    // ---------------------------------------------------------------- conditions

    function test_notBeforeTheSettlement() public {
        vm.expectRevert(IGedhoSeries.NotSettled.selector);
        _redeemYield(bob, 1e18);
        vm.expectRevert(IGedhoSeries.NotSettled.selector);
        _redeemFix(alice, 1e18);
    }

    function test_unknownSeries() public {
        _settle();
        uint256[2] memory ids = [uint256(0), 2];
        for (uint256 i; i < ids.length; ++i) {
            vm.startPrank(alice);
            vm.expectRevert(IGedhoSeries.NotSettled.selector);
            series.redeemYield(ids[i], 1e18, alice);
            vm.expectRevert(IGedhoSeries.NotSettled.selector);
            series.redeemFix(ids[i], 1e18, alice);
            vm.stopPrank();
        }
    }

    function test_needsAnAmount() public {
        _settle();
        vm.expectRevert(IGedhoSeries.ZeroAmount.selector);
        _redeemYield(bob, 0);
        vm.expectRevert(IGedhoSeries.ZeroAmount.selector);
        _redeemFix(alice, 0);
    }

    function test_needsTheTokens() public {
        _settle();
        _expectInsufficient(bob, 2500e18, 2500e18 + 1);
        _redeemYield(bob, 2500e18 + 1);
        _expectInsufficient(bob, 0, 1);
        _redeemFix(bob, 1);
        _expectInsufficient(stranger, 0, 1);
        _redeemYield(stranger, 1);
    }

    function test_notTwice() public {
        _settle();
        _redeemYield(bob, 2500e18);
        _expectInsufficient(bob, 0, 2500e18);
        _redeemYield(bob, 2500e18);
        _redeemFix(alice, 10_000e18);
        _expectInsufficient(alice, 0, 1);
        _redeemFix(alice, 1);
    }

    function test_needsAReceiver() public {
        _settle();
        bytes memory reason =
            abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0));
        vm.startPrank(alice);
        vm.expectRevert(reason);
        series.redeemYield(1, 1e18, address(0));
        vm.expectRevert(reason);
        series.redeemFix(1, 1e18, address(0));
    }

    /// @dev Tokens of another series are worth nothing here.
    function test_tokensOfAnotherSeries() public {
        _settle();
        vault.setReadyForSeries(true);
        _setMoney(20_000e6, 0, 0);
        _open();
        _mature();
        series.settle();
        vm.startPrank(alice);
        _expectInsufficient(alice, 0, 1e18);
        series.redeemYield(2, 1e18, alice);
        _expectInsufficient(alice, 0, 1e18);
        series.redeemFix(2, 1e18, alice);
    }

    function _expectInsufficient(address owner, uint256 balance, uint256 needed) private {
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, owner, balance, needed
            )
        );
    }
}
