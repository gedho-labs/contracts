// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {VmSafe} from "forge-std/Vm.sol";

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Everything that a split, a merge and a claim call. What they do not call cannot stop them; of
/// GedhoControl they only ask whether every market is paused.
contract SeriesCallsTest is SeriesSetup {
    struct Expected {
        address target;
        bytes4 selector;
    }

    Expected[] private _expected;
    ISeriesToken private _fix;
    ISeriesToken private _yield;

    function setUp() public override {
        super.setUp();
        _openAt(1.25e18);
        _split(alice, 100e18);
        (_fix, _yield) = _tokens();
    }

    function test_callsOfASplit() public {
        _expect(address(control), control.paused.selector);
        _expect(address(vault), vault.baseStatus.selector);
        _expect(address(vault), vault.transferFrom.selector);
        _expect(address(_fix), _fix.mint.selector);
        _expect(address(_yield), _yield.mint.selector);
        vm.startStateDiffRecording();
        _split(alice, 10e18);
        _compare();
    }

    function test_callsOfAMerge() public {
        _expect(address(control), control.paused.selector);
        _expect(address(_fix), _fix.burn.selector);
        _expect(address(_yield), _yield.burn.selector);
        _expect(address(vault), vault.transfer.selector);
        vm.startStateDiffRecording();
        _merge(alice, 10e18);
        _compare();
    }

    function test_callsOfAClaim() public {
        _setMoney(12_525e6, 100e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        series.settle();
        _expect(address(control), control.paused.selector);
        _expect(address(_yield), _yield.burn.selector);
        _expect(address(usdg), usdg.transfer.selector);
        _expect(address(control), control.paused.selector);
        _expect(address(_fix), _fix.burn.selector);
        _expect(address(vault), vault.transfer.selector);
        vm.startStateDiffRecording();
        vm.startPrank(alice);
        series.redeemYield(1, 10e18, alice);
        series.redeemFix(1, 10e18, alice);
        vm.stopPrank();
        _compare();
    }

    function _expect(address target, bytes4 selector) private {
        _expected.push(Expected(target, selector));
    }

    /// @dev All calls that the series made, in their order.
    function _compare() private {
        VmSafe.AccountAccess[] memory all = vm.stopAndReturnStateDiff();
        uint256 found;
        for (uint256 i; i < all.length; ++i) {
            if (all[i].accessor != address(series)) continue;
            if (all[i].kind == VmSafe.AccountAccessKind.Resume) continue;
            // The size of the code of a contract that is called next.
            if (all[i].kind == VmSafe.AccountAccessKind.Extcodesize) continue;
            // A proxy running its code: the call to the proxy is already counted.
            if (all[i].kind == VmSafe.AccountAccessKind.DelegateCall) continue;
            assertLt(found, _expected.length, "one more call");
            assertEq(all[i].account, _expected[found].target);
            assertEq(bytes4(all[i].data), _expected[found].selector);
            ++found;
        }
        assertEq(found, _expected.length, "a call is missing");
    }
}
