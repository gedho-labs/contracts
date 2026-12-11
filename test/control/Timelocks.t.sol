// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {ControlSetup} from "./ControlSetup.sol";

/// @notice The roles of the three timelocks after deployment, and what each of them can change.
contract TimelocksTest is ControlSetup {
    bytes32 internal adminRole;
    bytes32 internal canceller;

    function setUp() public {
        _deployControl();
        adminRole = timelock24.DEFAULT_ADMIN_ROLE();
        canceller = timelock24.CANCELLER_ROLE();
    }

    function test_the7DayTimelockIsTheOnlyAdminOfTheRoles() public view {
        TimelockController[3] memory all = [timelock24, timelock72, timelock7d];
        for (uint256 i; i < 3; ++i) {
            assertTrue(all[i].hasRole(adminRole, address(timelock7d)));
            assertFalse(all[i].hasRole(adminRole, address(this)));
            assertFalse(all[i].hasRole(adminRole, admin));
            assertFalse(all[i].hasRole(all[i].PROPOSER_ROLE(), address(this)));
        }
        assertFalse(timelock24.hasRole(adminRole, address(timelock24)));
        assertFalse(timelock72.hasRole(adminRole, address(timelock72)));
        assertTrue(timelock24.hasRole(canceller, guardian));
        assertTrue(timelock72.hasRole(canceller, guardian));
        assertFalse(timelock7d.hasRole(canceller, guardian));
    }

    function test_guardianCancelsAnOperationOf72Hours() public {
        bytes memory data = abi.encodeCall(IGedhoControl.setFee, (0));
        bytes32 id = _schedule(timelock72, address(control), data);
        vm.prank(guardian);
        timelock72.cancel(id);
        vm.warp(block.timestamp + 72 hours);
        vm.expectRevert();
        _execute(timelock72, address(control), data);
        assertEq(control.fee(), FEE);
    }

    function test_guardianCancelsAnOperationOf24Hours() public {
        bytes32 id = _schedule(timelock24, address(control), "");
        vm.prank(guardian);
        timelock24.cancel(id);
        assertFalse(timelock24.isOperation(id));
    }

    function test_adminCancelsInEveryTimelock() public {
        TimelockController[3] memory all = [timelock24, timelock72, timelock7d];
        for (uint256 i; i < 3; ++i) {
            bytes32 id = _schedule(all[i], address(control), "");
            vm.prank(admin);
            all[i].cancel(id);
            assertFalse(all[i].isOperation(id));
        }
    }

    function test_onlyTheMultisigExecutes() public {
        bytes memory data = abi.encodeCall(IGedhoControl.setFee, (0));
        _schedule(timelock72, address(control), data);
        vm.warp(block.timestamp + 72 hours);
        bytes32 executor = timelock72.EXECUTOR_ROLE();
        vm.prank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, executor
            )
        );
        timelock72.execute(address(control), 0, data, bytes32(0), bytes32(0));
    }

    /// @dev Neither shorter timelock can take the cancel role from the guardian, of itself or of the other.
    function test_shorterTimelocksCannotRemoveTheGuardian() public {
        bytes memory data = abi.encodeCall(IAccessControl.revokeRole, (canceller, guardian));
        _schedule(timelock24, address(timelock24), data);
        _schedule(timelock24, address(timelock72), data);
        _schedule(timelock72, address(timelock72), data);
        _schedule(timelock72, address(timelock24), data);
        vm.warp(block.timestamp + 72 hours);
        vm.expectRevert();
        _execute(timelock24, address(timelock24), data);
        vm.expectRevert();
        _execute(timelock24, address(timelock72), data);
        vm.expectRevert();
        _execute(timelock72, address(timelock72), data);
        vm.expectRevert();
        _execute(timelock72, address(timelock24), data);
        assertTrue(timelock24.hasRole(canceller, guardian));
        assertTrue(timelock72.hasRole(canceller, guardian));
    }

    function test_guardianIsReplacedOnlyAfter7Days() public {
        address next = makeAddr("next.guardian");
        (address[] memory targets, bytes[] memory payloads) = _replaceGuardian(next);
        uint256[] memory values = new uint256[](targets.length);
        vm.prank(admin);
        timelock7d.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), 7 days);
        bytes32 id =
            timelock7d.hashOperationBatch(targets, values, payloads, bytes32(0), bytes32(0));

        vm.prank(guardian);
        vm.expectRevert();
        timelock7d.cancel(id);

        vm.warp(block.timestamp + 7 days - 1);
        vm.prank(admin);
        vm.expectRevert();
        timelock7d.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));

        vm.warp(block.timestamp + 1);
        vm.prank(admin);
        timelock7d.executeBatch(targets, values, payloads, bytes32(0), bytes32(0));

        assertEq(control.guardian(), next);
        assertTrue(timelock24.hasRole(canceller, next));
        assertTrue(timelock72.hasRole(canceller, next));
        assertFalse(timelock24.hasRole(canceller, guardian));
        assertFalse(timelock72.hasRole(canceller, guardian));
    }

    /// @dev Lowering a delay is an operation of the timelock itself: it waits and can be cancelled.
    function test_loweringTheDelayWaitsAndCanBeCancelled() public {
        bytes memory data = abi.encodeCall(TimelockController.updateDelay, (1 hours));
        bytes32 id = _schedule(timelock72, address(timelock72), data);
        vm.warp(block.timestamp + 72 hours - 1);
        vm.expectRevert();
        _execute(timelock72, address(timelock72), data);
        vm.prank(guardian);
        timelock72.cancel(id);
        vm.warp(block.timestamp + 1);
        vm.expectRevert();
        _execute(timelock72, address(timelock72), data);
        assertEq(timelock72.getMinDelay(), 72 hours);
    }

    /// @dev One batch of the 7 day timelock: GedhoControl and the cancel role in both shorter timelocks.
    function _replaceGuardian(address next)
        private
        view
        returns (address[] memory targets, bytes[] memory payloads)
    {
        targets = new address[](5);
        payloads = new bytes[](5);
        targets[0] = address(control);
        payloads[0] = abi.encodeCall(IGedhoControl.setGuardian, (next));
        TimelockController[2] memory shorter = [timelock24, timelock72];
        for (uint256 i; i < 2; ++i) {
            targets[1 + 2 * i] = address(shorter[i]);
            payloads[1 + 2 * i] = abi.encodeCall(IAccessControl.revokeRole, (canceller, guardian));
            targets[2 + 2 * i] = address(shorter[i]);
            payloads[2 + 2 * i] = abi.encodeCall(IAccessControl.grantRole, (canceller, next));
        }
    }
}
