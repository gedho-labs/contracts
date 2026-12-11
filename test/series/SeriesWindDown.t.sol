// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice A series that was open when the vault wound down. A pack is worth what its shares earn. Yield
/// gets that first up to its claim at the last report, and Fix the rest and all of the asset.
contract SeriesWindDownTest is SeriesSetup {
    /// @dev The index rose by 0.004 USD per share since the series opened.
    int256 internal constant RISE = 0.004e18;

    function setUp() public override {
        super.setUp();
        _openAt(1e18);
        _split(alice, 6000e18);
        vault.setFundingIndex(series.seriesInfo(1).indexAtOpen + RISE);
    }

    function _windDown() internal {
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vault.startWindDown();
    }

    /// @dev USDG for all shares, shared at once.
    function _arrive(uint256 amount) internal {
        usdg.mint(address(vault), amount);
        vault.windDownDistribute();
    }

    function _redeem(address owner, uint256 fix, uint256 yield) internal returns (uint256 got) {
        vm.prank(owner);
        (got,) = series.windDownRedeem(fix, yield);
    }

    /// @dev USDG of one pack, 18 decimals.
    function _pack() internal view returns (uint256) {
        (uint256 perShare,) = vault.windDownPerShare();
        return Math.mulDiv(series.seriesInfo(1).sharesPerPack, perShare, P.SHARE_UNIT);
    }

    // ---------------------------------------------------------------- start

    function test_theLimitOfYieldIsItsClaimAtTheLastReport() public {
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesWoundDown(1, 6000e18, 0.004e18);
        _windDown();
        assertEq(series.seriesInfo(1).yieldLimit, 0.004e18);
    }

    function test_noLimitWhenTheIndexFell() public {
        vault.setFundingIndex(series.seriesInfo(1).indexAtOpen - RISE);
        _windDown();
        assertEq(series.seriesInfo(1).yieldLimit, 0);
    }

    /// @dev Split stops, and merge goes on for the pairs that were not redeemed.
    function test_splitStopsAndMergeGoesOn() public {
        _windDown();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.WindDown)
        );
        series.split(1e18, alice);
        assertEq(_merge(alice, 1000e18), 1000e18);
        _redeem(alice, 500e18, 0);
        assertEq(_merge(alice, 4500e18), 4500e18);
        vm.prank(alice);
        vm.expectRevert();
        series.merge(1e18, alice);
    }

    function test_onlyInTheWindDown() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.Normal));
        series.windDownRedeem(1e18, 1e18);
    }

    function test_onlyTheVaultBegins() public {
        vm.expectRevert(IGedhoSeries.NotVault.selector);
        series.beginWindDown();
    }

    // ---------------------------------------------------------------- values

    /// @dev Fix and Yield of the same packs get what the shares of the packs get, as a share would.
    function test_fixAndYieldTogetherAreThePack() public {
        _windDown();
        _arrive(10_020e6);
        uint256 got = _redeem(alice, 6000e18, 6000e18);
        assertEq(got, Math.mulDiv(6000e18, _pack(), 1e30));
        vm.prank(alice);
        (uint256 asShares,) = vault.windDownClaim(4000e18);
        assertApproxEqAbs(got * 4000, asShares * 6000, 6000);
        Series memory s = series.seriesInfo(1);
        assertEq(s.lockedShares, 0);
        assertEq(s.packsExchanged, 6000e18);
    }

    /// @dev Yield takes the first 0.004 of each pack, Fix the rest.
    function test_yieldFirstUpToItsLimit() public {
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        vm.prank(alice);
        yield.transfer(bob, 6000e18);
        _windDown();

        _arrive(20e6);
        uint256 pack = _pack();
        assertLt(pack, 0.004e18);
        uint256 first = _redeem(bob, 0, 6000e18);
        assertEq(first, Math.mulDiv(6000e18, pack, 1e30));
        assertEq(_redeem(alice, 6000e18, 0), 0, "Fix waits for Yield");

        _arrive(10_000e6);
        pack = _pack();
        assertGt(pack, 0.004e18);
        assertEq(first + _redeem(bob, 0, 0), Math.mulDiv(6000e18, 0.004e18, 1e30));
        assertEq(_redeem(alice, 0, 0), Math.mulDiv(6000e18, pack - 0.004e18, 1e30));
        assertEq(fix.balanceOf(alice), 0);
    }

    /// @dev The asset that is shared after 30 days goes to Fix.
    function test_assetGoesToFix() public {
        (, ISeriesToken yield) = _tokens();
        vm.prank(alice);
        yield.transfer(bob, 6000e18);
        deal(address(asset), address(vault), 10_020e18);
        _windDown();
        vm.warp(block.timestamp + 30 days);
        vault.windDownDistribute();
        vm.prank(bob);
        (, uint256 toYield) = series.windDownRedeem(0, 6000e18);
        vm.prank(alice);
        (, uint256 toFix) = series.windDownRedeem(6000e18, 0);
        assertEq(toYield, 0);
        assertEq(toFix, 6000e18);
        assertEq(asset.balanceOf(alice), 6000e18);
    }

    /// @dev Burns are not transfers, so the pause does not stop the wind-down.
    function test_redeemDuringAPause() public {
        _windDown();
        _arrive(10_020e6);
        vm.prank(guardian);
        control.pause();
        assertGt(_redeem(alice, 1000e18, 1000e18), 0);
    }

    /// @dev A series that was settled before keeps its own claims.
    function test_settledSeriesIsNotWoundDown() public {
        _mature();
        series.setSettled(0, 0);
        _windDown();
        vm.prank(alice);
        vm.expectRevert(IGedhoSeries.AlreadySettled.selector);
        series.windDownRedeem(1e18, 0);
    }

    // ---------------------------------------------------------------- nothing works but the chain

    /// @dev Chainlink is dead, Lighter fails every call, and a pause is on: the wind-down still pays.
    function test_withoutChainlinkLighterOrUnpause() public {
        vm.warp(block.timestamp + 14 days + 1 hours);
        vault.startWindDown();
        deal(address(asset), address(vault), 1e18);
        feed.setBroken(true);
        vm.mockCallRevert(address(lighter), bytes(""), "gone");
        vm.prank(guardian);
        control.pause();

        usdg.mint(address(vault), 10_000e6);
        (uint256 shared,) = vault.windDownDistribute();
        assertGt(shared, 10_000e6);
        assertGt(_redeem(alice, 6000e18, 6000e18), 0);
        vm.prank(alice);
        (uint256 got,) = vault.windDownClaim(1000e18);
        assertGt(got, 0);

        vm.warp(block.timestamp + 30 days);
        (, uint256 assetShared) = vault.windDownDistribute();
        assertEq(assetShared, 1e18);
        vm.prank(alice);
        (, uint256 assetPaid) = series.windDownRedeem(0, 0);
        assertGt(assetPaid, 0);
    }
}
