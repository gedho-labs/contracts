// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {GedhoControl} from "../../src/control/GedhoControl.sol";
import {
    IGedhoAccess,
    IGedhoControl,
    IGedhoUpgradeable
} from "../../src/interfaces/IGedhoControl.sol";
import {ControlSetup} from "./ControlSetup.sol";
import {ControlV2, OtherControl} from "./ControlV2.sol";

contract GedhoControlTest is ControlSetup {
    function setUp() public {
        _deployControl();
    }

    // ---------------------------------------------------------------- pause

    function test_guardianPausesAndAdminUnpauses() public {
        vm.prank(guardian);
        control.pause();
        assertTrue(control.paused());
        vm.prank(admin);
        control.unpause();
        assertFalse(control.paused());
    }

    function test_pauseEndsByItselfAfter14Days() public {
        vm.prank(guardian);
        control.pause();
        vm.warp(block.timestamp + P.PAUSE_LENGTH - 1);
        assertTrue(control.paused());
        vm.warp(block.timestamp + 1);
        assertFalse(control.paused());
    }

    function test_pauseAgainRestarts14Days() public {
        vm.startPrank(guardian);
        control.pause();
        vm.warp(block.timestamp + 13 days);
        control.pause();
        assertEq(control.pausedUntil(), block.timestamp + P.PAUSE_LENGTH);
        vm.warp(block.timestamp + 20 days);
        assertFalse(control.paused());
        control.pause();
        assertTrue(control.paused());
        vm.stopPrank();
    }

    function test_onlyGuardianPauses() public {
        vm.prank(admin);
        vm.expectRevert(IGedhoControl.NotGuardian.selector);
        control.pause();
    }

    function test_onlyAdminUnpauses() public {
        vm.startPrank(guardian);
        control.pause();
        vm.expectRevert(IGedhoAccess.NotAdmin.selector);
        control.unpause();
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- setters

    function test_feeAndTreasuryOnlyThrough72Hours() public {
        address other = makeAddr("other.treasury");
        _throughTimelock(
            timelock72, address(control), abi.encodeCall(IGedhoControl.setFee, (0.2e18))
        );
        _throughTimelock(
            timelock72, address(control), abi.encodeCall(IGedhoControl.setTreasury, (other))
        );
        assertEq(control.fee(), 0.2e18);
        assertEq(control.treasury(), other);

        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setFee(0);
        vm.prank(address(timelock7d));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setFee(0);
        vm.prank(address(timelock24));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setTreasury(other);
    }

    function test_feeAbove20PercentAndZeroAddressesFail() public {
        vm.startPrank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IGedhoControl.FeeTooHigh.selector, P.MAX_FEE));
        control.setFee(0.21e18);
        vm.expectRevert(IGedhoControl.ZeroAddress.selector);
        control.setTreasury(address(0));
        vm.expectRevert(IGedhoControl.ZeroAddress.selector);
        control.setAdmin(address(0));
        vm.stopPrank();
    }

    function test_rolesOnlyThroughTheirTimelock() public {
        address other = makeAddr("other");
        vm.startPrank(address(timelock72));
        control.setAdmin(other);
        control.setTimelock24(other);
        control.setTimelock72(other);
        vm.stopPrank();
        assertEq(control.admin(), other);
        assertEq(control.timelock24(), other);
        assertEq(control.timelock72(), other);

        vm.startPrank(address(timelock7d));
        control.setGuardian(other);
        control.setTimelock7d(other);
        vm.stopPrank();
        assertEq(control.guardian(), other);
        assertEq(control.timelock7d(), other);
    }

    /// @dev Otherwise the 72 hour timelock could put an address of its choice there, and that address could
    /// replace the guardian at once.
    function test_the72HourTimelockCannotReplaceThe7DayTimelock() public {
        vm.startPrank(address(timelock72));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setTimelock7d(address(timelock72));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setGuardian(address(timelock72));
        vm.stopPrank();
    }

    function test_the7DayTimelockOnlyReplacesTheGuardian() public {
        vm.startPrank(address(timelock7d));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setTimelock72(address(timelock7d));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        control.setAdmin(address(timelock7d));
        address next = address(new ControlV2());
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(control)).upgradeToAndCall(next, "");
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- upgrade

    function test_upgradeThrough72HoursKeepsTheRoles() public {
        address next = address(new ControlV2());
        bytes memory data = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (next, ""));
        _throughTimelock(timelock72, address(control), data);
        assertEq(control.version(), 2);
        assertEq(control.admin(), admin);
        assertEq(control.guardian(), guardian);
        assertEq(control.timelock72(), address(timelock72));
        assertEq(control.fee(), FEE);
    }

    function test_upgradeNeedsAHigherVersionAndTheSameFingerprint() public {
        vm.startPrank(address(timelock72));
        address same = address(new GedhoControl());
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.VersionNotHigher.selector, 1, 1));
        UUPSUpgradeable(address(control)).upgradeToAndCall(same, "");
        address other = address(new OtherControl());
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        UUPSUpgradeable(address(control)).upgradeToAndCall(other, "");
        vm.stopPrank();

        address next = address(new ControlV2());
        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(control)).upgradeToAndCall(next, "");
    }

    function test_initializeOnlyOnceAndNeverOnTheImplementation() public {
        IGedhoControl.Roles memory roles;
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        control.initialize(roles, 0);
        GedhoControl implementation = new GedhoControl();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(roles, 0);
    }

    /// @dev The roles are in the slot of ERC-7201 for "gedho.storage.Control".
    function test_storageIsInItsNamespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("gedho.storage.Control")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(address(uint160(uint256(vm.load(address(control), slot)))), admin);
    }
}
