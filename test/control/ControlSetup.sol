// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {GedhoControl} from "../../src/control/GedhoControl.sol";
import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";

/// @notice GedhoControl behind its proxy, and the three timelocks with their roles as they are deployed.
abstract contract ControlSetup is Test {
    uint256 internal constant FEE = 0.1e18;

    /// @dev Protocol fee when GedhoControl is deployed.
    uint256 internal initialFee = FEE;

    /// @dev Multisig of the team.
    address internal admin = makeAddr("gedho.admin");
    address internal guardian = makeAddr("gedho.guardian");
    address internal treasury = makeAddr("gedho.treasury");
    TimelockController internal timelock24;
    TimelockController internal timelock72;
    TimelockController internal timelock7d;
    IGedhoControl internal control;

    /// @dev The multisig proposes and executes everywhere. The guardian cancels in the 24 and 72 hour
    /// timelocks. The 7 day timelock is the only admin of the roles of all three.
    function _deployControl() internal {
        address[] memory team = new address[](1);
        team[0] = admin;
        timelock7d = new TimelockController(7 days, team, team, address(0));
        timelock24 = _shorterTimelock(24 hours, team);
        timelock72 = _shorterTimelock(72 hours, team);
        IGedhoControl.Roles memory roles = IGedhoControl.Roles({
            admin: admin,
            guardian: guardian,
            timelock24: address(timelock24),
            timelock72: address(timelock72),
            timelock7d: address(timelock7d),
            treasury: treasury
        });
        control = IGedhoControl(
            address(
                new ERC1967Proxy(
                    address(new GedhoControl()),
                    abi.encodeCall(IGedhoControl.initialize, (roles, initialFee))
                )
            )
        );
    }

    /// @dev The deployer holds the roles only for the moment it hands them to the 7 day timelock.
    function _shorterTimelock(uint256 delay, address[] memory team)
        private
        returns (TimelockController timelock)
    {
        timelock = new TimelockController(delay, team, team, address(this));
        bytes32 adminRole = timelock.DEFAULT_ADMIN_ROLE();
        timelock.grantRole(timelock.CANCELLER_ROLE(), guardian);
        timelock.grantRole(adminRole, address(timelock7d));
        timelock.revokeRole(adminRole, address(timelock));
        timelock.renounceRole(adminRole, address(this));
    }

    // ---------------------------------------------------------------- operations

    /// @dev Schedules a call as the multisig and returns its id.
    function _schedule(TimelockController timelock, address target, bytes memory data)
        internal
        returns (bytes32 id)
    {
        uint256 delay = timelock.getMinDelay();
        vm.prank(admin);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), delay);
        return timelock.hashOperation(target, 0, data, bytes32(0), bytes32(0));
    }

    function _execute(TimelockController timelock, address target, bytes memory data) internal {
        vm.prank(admin);
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    /// @dev Schedules, waits and executes as the multisig.
    function _throughTimelock(TimelockController timelock, address target, bytes memory data)
        internal
    {
        _schedule(timelock, target, data);
        vm.warp(block.timestamp + timelock.getMinDelay());
        _execute(timelock, target, data);
    }
}
