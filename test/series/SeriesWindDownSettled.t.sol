// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice A series that was settled before the wind-down keeps its claims. The Yield that is still at
/// Lighter is paid before anything is shared.
contract SeriesWindDownSettledTest is SeriesSetup {
    ISeriesToken internal fix;
    ISeriesToken internal yield;

    /// @dev 40 USD of Yield, of which 15 are still at Lighter.
    function setUp() public override {
        super.setUp();
        _openAt(1e18);
        _split(alice, 10_000e18);
        (fix, yield) = _tokens();
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        vault.setFundingIndex(0.004e18);
        _mature();
        series.settle();
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vault.startWindDown();
    }

    function test_seriesIsPaidFirst() public {
        usdg.mint(address(vault), 20e6);
        (uint256 shared,) = vault.windDownDistribute();
        assertEq(shared, 5e6);
        assertEq(series.seriesInfo(1).yieldUsdgFunded, series.seriesInfo(1).yieldUsdg);
        vm.prank(alice);
        assertEq(series.redeemYield(1, 10_000e18, alice), 40e6);
    }

    /// @dev Fix becomes FV as always, and the FV is claimed in the wind-down.
    function test_fixBecomesSharesThatAreClaimed() public {
        usdg.mint(address(vault), 1000e6);
        vault.windDownDistribute();
        vm.startPrank(alice);
        uint256 shares = series.redeemFix(1, 10_000e18, alice);
        (uint256 got,) = vault.windDownClaim(shares);
        vm.stopPrank();
        assertGt(got, 0);
        vm.expectRevert();
        series.windDownRedeem(1, 0);
    }
}
