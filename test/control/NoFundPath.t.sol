// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {IVaultExtension} from "../../src/interfaces/IGedhoVault.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultSetup} from "../vault/VaultSetup.sol";
import {VaultHarnessV2} from "../vault/VaultUpgrade.t.sol";

/// @notice New code that sends all USDG of the vault away. Its values are right, so only the timelock and
/// the guardian stand in its way.
contract Drainer is VaultHarnessV2 {
    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultHarnessV2(a, extension, windDown)
    {}

    function drain(address to) external {
        USDG.transfer(to, USDG.balanceOf(address(this)));
    }
}

/// @notice I8 with the roles: Admin, the guardian and the timelocks have no way to send money of users to
/// an address they choose, except an upgrade that waits 72 hours in view of everyone.
contract NoFundPathTest is VaultSetup {
    address internal holder = makeAddr("gedho.holder");

    function setUp() public override {
        super.setUp();
        _seed();
        vault.mint(holder, 7e18);
        usdg.mint(address(vault), 1000e6);
    }

    function _money() internal view returns (bytes memory) {
        return abi.encode(
            usdg.balanceOf(address(vault)),
            asset.balanceOf(address(vault)),
            vault.balanceOf(holder),
            vault.totalSupply(),
            vault.book()
        );
    }

    /// @dev Every function that only a role can call, with any address and number.
    function _privileged(address who, uint256 number) internal view returns (bytes[] memory calls) {
        calls = new bytes[](13);
        calls[0] = abi.encodeCall(IGedhoControl.setGuardian, (who));
        calls[1] = abi.encodeCall(IGedhoControl.setAdmin, (who));
        calls[2] = abi.encodeCall(IGedhoControl.setTimelock24, (who));
        calls[3] = abi.encodeCall(IGedhoControl.setTimelock72, (who));
        calls[4] = abi.encodeCall(IGedhoControl.setTimelock7d, (who));
        calls[5] = abi.encodeCall(IGedhoControl.setTreasury, (who));
        calls[6] = abi.encodeCall(IGedhoControl.setFee, (number));
        calls[7] = abi.encodeCall(IGedhoControl.pause, ());
        calls[8] = abi.encodeCall(IGedhoControl.unpause, ());
        calls[9] = abi.encodeCall(IVaultExtension.setOperator, (who, uint8(number), ""));
        calls[10] = abi.encodeCall(IVaultExtension.setCodec, (who));
        calls[11] = abi.encodeCall(IVaultExtension.seed, ());
        calls[12] = abi.encodeCall(IVaultExtension.closeAll, ());
    }

    /// @dev Valid arguments, so that every setter of GedhoControl really runs for its role.
    function testFuzz_rolesMoveNoMoneyOfUsers(address who, uint256 number) public {
        vm.assume(who != address(0) && who != address(codec));
        number = bound(number, 0, P.MAX_FEE);
        bytes memory before = _money();
        address[5] memory roles =
            [admin, guardian, address(timelock24), address(timelock72), address(timelock7d)];
        bytes[] memory calls = _privileged(who, number);
        uint256 succeeded;
        for (uint256 r; r < roles.length; ++r) {
            for (uint256 i; i < calls.length; ++i) {
                // Each call alone, so that an earlier one does not take a role away from a later one.
                uint256 snapshot = vm.snapshotState();
                address target = i < 9 ? address(control) : address(vault);
                vm.prank(roles[r]);
                (bool ok,) = target.call(calls[i]);
                if (ok) ++succeeded;
                assertEq(_money(), before);
                vm.revertToState(snapshot);
            }
        }
        // The nine functions of GedhoControl run, each for its own role, and closeAll for Admin, which
        // only closes the short. setOperator gets an empty key and setCodec is not this market's codec,
        // so those calls fail.
        assertEq(succeeded, 10);
    }

    /// @dev Covers AE5: the drain waits in the 72 hour timelock, and the guardian cancels it.
    function test_guardianCancelsADrain() public {
        VaultAddresses memory a = _addresses();
        (address extension, address windDown) = _codeFor(a, address(vault));
        address drainer = address(new Drainer(a, extension, windDown));
        bytes memory data = abi.encodeCall(
            UUPSUpgradeable.upgradeToAndCall, (drainer, abi.encodeCall(Drainer.drain, (stranger)))
        );
        bytes32 id = _schedule(timelock72, address(vault), data);
        bytes memory before = _money();

        vm.prank(guardian);
        timelock72.cancel(id);
        vm.warp(block.timestamp + 72 hours);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        _execute(timelock72, address(vault), data);
        assertEq(_money(), before);
        assertEq(usdg.balanceOf(stranger), 0);
    }
}
