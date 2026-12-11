// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Takes what the vault allows it, as Lighter could after a change.
contract Taker {
    error Refused();

    function take(IERC20 token, uint256 amount) external {
        token.transferFrom(msg.sender, address(this), amount);
    }

    function fail() external pure {
        revert Refused();
    }

    function nothing() external {}
}

contract VaultCommandsTest is VaultSetup {
    Taker internal taker;

    function setUp() public override {
        super.setUp();
        taker = new Taker();
        usdg.mint(address(vault), 100e6);
        asset.mint(address(vault), 1e18);
    }

    function test_commandReachesItsTarget() public {
        codec.setTarget(address(taker));
        vm.expectCall(address(taker), abi.encodeCall(Taker.nothing, ()));
        vault.sendCommand(abi.encodeCall(Taker.nothing, ()));
    }

    function test_commandReachesLighter() public {
        _seed();
        uint64 open = lighter.openPriorityRequestCount();
        vault.sendCommand(codec.cancelAllOrders(vault.lighterAccount()));
        assertEq(lighter.openPriorityRequestCount(), open + 1);
    }

    function test_reasonOfAFailureIsKept() public {
        codec.setTarget(address(taker));
        vm.expectRevert(Taker.Refused.selector);
        vault.sendCommand(abi.encodeCall(Taker.fail, ()));
    }

    function test_targetWithoutCodeFails() public {
        codec.setTarget(stranger);
        vm.expectRevert(abi.encodeWithSelector(Address.AddressEmptyCode.selector, stranger));
        vault.sendCommand(abi.encodeCall(Taker.nothing, ()));
    }

    function test_forbiddenTargets() public {
        VaultAddresses memory a = _addresses();
        address[15] memory targets = [
            address(usdg),
            address(asset),
            address(vault),
            a.queue,
            a.series,
            a.oracle,
            address(pool),
            a.swapRouter,
            a.poolFactory,
            a.positionManager,
            address(control),
            treasury,
            address(timelock24),
            address(timelock72),
            address(timelock7d)
        ];
        for (uint256 i; i < targets.length; ++i) {
            codec.setTarget(targets[i]);
            vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
            vault.sendCommand(abi.encodeCall(Taker.nothing, ()));
        }
    }

    /// @dev Even with an allowance that should not exist.
    function test_commandThatCostsMoneyFails() public {
        codec.setTarget(address(taker));
        vm.startPrank(address(vault));
        usdg.approve(address(taker), 1);
        asset.approve(address(taker), 1);
        vm.stopPrank();
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        vault.sendCommand(abi.encodeCall(Taker.take, (usdg, 1)));
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        vault.sendCommand(abi.encodeCall(Taker.take, (asset, 1)));
    }

    /// @dev The deposit of the vault leaves no allowance that a codec could use for another receiver.
    function test_codecCannotDepositForSomebodyElse() public {
        _seed();
        bytes memory data = abi.encodeCall(IZkLighter.deposit, (stranger, 3, 0, 1e6));
        vm.expectRevert();
        vault.sendCommand(data);
        assertEq(lighter.addressToAccountIndex(stranger), 0);
    }

    // ---------------------------------------------------------------- commands that may be refused

    function test_acceptedCommand() public {
        codec.setTarget(address(taker));
        vm.expectCall(address(taker), abi.encodeCall(Taker.nothing, ()));
        assertTrue(vault.trySendCommand(abi.encodeCall(Taker.nothing, ())));
    }

    function test_refusedCommandDoesNotFail() public {
        codec.setTarget(address(taker));
        assertFalse(vault.trySendCommand(abi.encodeCall(Taker.fail, ())));
    }

    /// @dev A call to an address without code succeeds and does nothing.
    function test_targetWithoutCodeIsARefusal() public {
        codec.setTarget(stranger);
        assertFalse(vault.trySendCommand(abi.encodeCall(Taker.nothing, ())));
    }

    /// @dev What a codec may not do stays forbidden.
    function test_misbehaviourIsNoRefusal() public {
        codec.setTarget(address(usdg));
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        vault.trySendCommand(abi.encodeCall(Taker.nothing, ()));

        codec.setTarget(address(taker));
        vm.prank(address(vault));
        asset.approve(address(taker), 1);
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        vault.trySendCommand(abi.encodeCall(Taker.take, (asset, 1)));
    }
}
