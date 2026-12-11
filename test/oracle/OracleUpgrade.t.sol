// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {
    IGedhoAccess,
    IGedhoControl,
    IGedhoUpgradeable
} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {ReportOracle} from "../../src/oracle/ReportOracle.sol";
import {OracleSetup} from "./OracleSetup.sol";

/// @notice The next version of the oracle, with nothing else changed.
contract ReportOracleV2 is ReportOracle {
    constructor(IGedhoVault vault, IGedhoControl control) ReportOracle(vault, control) {}

    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice The oracle behind its proxy.
contract OracleUpgradeTest is OracleSetup {
    function test_upgradeThrough72HoursKeepsTheReports() public {
        vm.warp(HOUR + 1 hours + 1 minutes);
        _both(_hourly(HOUR + 1 hours));
        uint64 number = oracle.lastNumber();
        assertEq(number, 1);
        address next = address(new ReportOracleV2(vault, control));
        bytes memory data = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (next, ""));
        _throughTimelock(timelock72, address(oracle), data);
        assertEq(oracle.version(), 2);
        assertEq(oracle.lastNumber(), number);
        assertEq(oracle.secondReporter(), reporter);
    }

    function test_onlyThe72HourTimelockUpgrades() public {
        address next = address(new ReportOracleV2(vault, control));
        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(oracle)).upgradeToAndCall(next, "");
    }

    function test_otherValuesAreRefused() public {
        address other = address(new ReportOracleV2(vault, IGedhoControl(stranger)));
        vm.prank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        UUPSUpgradeable(address(oracle)).upgradeToAndCall(other, "");
    }

    function test_initializeOnlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        oracle.initialize(stranger);
    }
}
