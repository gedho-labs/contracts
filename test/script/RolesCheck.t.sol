// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {RolesCheck} from "../../script/RolesCheck.sol";

contract Owners {
    address[] private _owners;

    constructor(address[] memory owners_) {
        _owners = owners_;
    }

    function getOwners() external view returns (address[] memory) {
        return _owners;
    }
}

contract RolesCheckHarness {
    function requireSeparate(address guardian, address team) external view {
        RolesCheck.requireSeparate(guardian, team);
    }
}

contract RolesCheckTest is Test {
    RolesCheckHarness internal harness = new RolesCheckHarness();

    function test_twoEoaAreFine() public view {
        harness.requireSeparate(address(1), address(2));
    }

    function test_sameEoaReverts() public {
        vm.expectRevert(RolesCheck.GuardianIsTeam.selector);
        harness.requireSeparate(address(1), address(1));
    }

    function test_sharedSignerReverts() public {
        address shared = address(3);
        Owners guardian = new Owners(_one(shared));
        Owners team = new Owners(_one(shared));
        vm.expectRevert(RolesCheck.GuardianIsTeam.selector);
        harness.requireSeparate(address(guardian), address(team));
    }

    function test_eoaOnTheOtherMultisigReverts() public {
        address guardian = address(4);
        Owners team = new Owners(_one(guardian));
        vm.expectRevert(RolesCheck.GuardianIsTeam.selector);
        harness.requireSeparate(guardian, address(team));
    }

    function test_disjointSignersAreFine() public {
        Owners guardian = new Owners(_one(address(5)));
        Owners team = new Owners(_one(address(6)));
        harness.requireSeparate(address(guardian), address(team));
    }

    function _one(address a) private pure returns (address[] memory owners) {
        owners = new address[](1);
        owners[0] = a;
    }
}
