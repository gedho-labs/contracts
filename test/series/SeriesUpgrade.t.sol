// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {
    IGedhoAccess,
    IGedhoControl,
    IGedhoUpgradeable
} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {SeriesHarness} from "./SeriesHarness.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice The next version of the series contract, with nothing else changed.
contract SeriesHarnessV2 is SeriesHarness {
    constructor(
        IGedhoControl control,
        IGedhoVault vault,
        IGedhoQueue queue,
        IReportOracle oracle,
        IZkLighter lighter,
        IERC20 usdg,
        uint256 length
    ) SeriesHarness(control, vault, queue, oracle, lighter, usdg, length) {}

    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice The series contract behind its proxy. Fix and Yield are not upgraded and keep pointing at it.
contract SeriesUpgradeTest is SeriesSetup {
    function _next(IGedhoControl control_) internal returns (address) {
        return address(
            new SeriesHarnessV2(
                control_,
                vault,
                IGedhoQueue(address(queue)),
                IReportOracle(address(oracle)),
                IZkLighter(address(lighter)),
                usdg,
                _seriesLength()
            )
        );
    }

    /// @dev Tokens issued before the upgrade still work with the new code.
    function test_upgradeKeepsTheTokensOfASeries() public {
        _openAt(1e18);
        _split(alice, 100e18);
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        bytes memory data = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_next(control), ""));
        _throughTimelock(timelock72, address(series), data);

        assertEq(series.version(), 2);
        assertEq(fix.series(), address(series));
        assertEq(yield.series(), address(series));
        _merge(alice, 40e18);
        assertEq(fix.balanceOf(alice), 60e18);
        assertEq(yield.balanceOf(alice), 60e18);
    }

    function test_onlyThe72HourTimelockUpgrades() public {
        address next = _next(control);
        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(series)).upgradeToAndCall(next, "");
    }

    function test_otherValuesAreRefused() public {
        address other = _next(IGedhoControl(stranger));
        vm.prank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        UUPSUpgradeable(address(series)).upgradeToAndCall(other, "");
    }
}
