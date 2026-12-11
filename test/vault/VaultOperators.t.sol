// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {IGedhoAccess} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {LighterCommands} from "../../src/libraries/LighterCommands.sol";
import {Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Operators, the codec and a withdrawal from a subaccount.
contract VaultOperatorsTest is VaultSetup {
    address internal operator = makeAddr("gedho.operator");
    bytes internal key;

    function setUp() public override {
        super.setUp();
        key = new bytes(40);
        key[0] = 0x01;
        _seed();
    }

    function test_setOperatorInstallsTheKey() public {
        _setOperator(operator, 4);
        lighter.processAll();
        assertTrue(vault.isOperator(operator));
        assertEq(lighter.apiKey(vault.lighterAccount(), 4), key);
    }

    function test_setOperatorBeforeTheSeedDoesNothing() public {
        vault = _newVault(_addresses());
        vm.prank(address(timelock24));
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.setOperator(operator, 4, key);
    }

    function test_slotsOfTheAppsAreRefused() public {
        vm.prank(address(timelock24));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.BadApiKeySlot.selector, 3));
        vault.setOperator(operator, 3, key);
    }

    function test_operatorAfter24Hours() public {
        bytes memory data = abi.encodeCall(vault.setOperator, (operator, 4, key));
        _schedule(timelock24, address(vault), data);
        vm.warp(block.timestamp + 24 hours - 1);
        vm.expectPartialRevert(TimelockController.TimelockUnexpectedOperationState.selector);
        _execute(timelock24, address(vault), data);
        assertFalse(vault.isOperator(operator));

        vm.warp(block.timestamp + 1);
        _execute(timelock24, address(vault), data);
        assertTrue(vault.isOperator(operator));
    }

    function test_guardianCancelsANewOperator() public {
        bytes memory data = abi.encodeCall(vault.setOperator, (operator, 4, key));
        bytes32 id = _schedule(timelock24, address(vault), data);
        vm.prank(guardian);
        timelock24.cancel(id);
        vm.warp(block.timestamp + 24 hours);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        _execute(timelock24, address(vault), data);
        assertFalse(vault.isOperator(operator));
    }

    function test_noOneElseInstallsAnOperator() public {
        address[5] memory others =
            [admin, guardian, address(timelock72), address(timelock7d), stranger];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(IGedhoAccess.NotTimelock.selector);
            vault.setOperator(operator, 4, key);
        }
        assertFalse(vault.isOperator(operator));
    }

    function test_onlyAdminRevokes() public {
        _setOperator(operator, 4);
        address[6] memory others = [
            guardian,
            address(timelock24),
            address(timelock72),
            address(timelock7d),
            operator,
            stranger
        ];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(IGedhoAccess.NotAdmin.selector);
            vault.revokeOperator(operator);
        }
        assertTrue(vault.isOperator(operator));
    }

    function test_revokeRemovesTheKeyEvenWhenRepeated() public {
        _setOperator(operator, 4);
        vm.prank(admin);
        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(4, true);
        vault.revokeOperator(operator);
        assertFalse(vault.isOperator(operator));
        lighter.processAll();
        assertEq(keccak256(lighter.apiKey(vault.lighterAccount(), 4)), keccak256(_ownerless()));

        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(4, true);
        vault.removeRevokedKey(4);
    }

    function test_removeRevokedKeyWhilePausedIsAdmin() public {
        _setOperator(operator, 4);
        vm.prank(admin);
        vault.revokeOperator(operator);
        vm.prank(guardian);
        control.pause();
        vm.expectRevert(IGedhoAccess.Paused.selector);
        vault.removeRevokedKey(4);
        vm.prank(admin);
        vault.removeRevokedKey(4);
    }

    function test_aNewOperatorClearsTheRevokedSlot() public {
        _setOperator(operator, 4);
        vm.prank(admin);
        vault.revokeOperator(operator);
        address next = makeAddr("gedho.next");
        _setOperator(next, 4);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.removeRevokedKey(4);
        assertTrue(vault.isOperator(next));
    }

    /// @dev One address holds one slot, and one slot one address.
    function test_operatorOrSlotTakenIsRefused() public {
        _setOperator(operator, 4);
        vm.startPrank(address(timelock24));
        vm.expectRevert(IVaultErrors.OperatorExists.selector);
        vault.setOperator(operator, 5, key);
        vm.expectRevert(IVaultErrors.OperatorExists.selector);
        vault.setOperator(makeAddr("gedho.next"), 4, key);
        vm.expectRevert(IVaultErrors.OperatorExists.selector);
        vault.setOperator(address(0), 5, key);
        vm.stopPrank();
    }

    function test_removeKeyOfASlotThatWasNotRevoked() public {
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.removeRevokedKey(4);
        _setOperator(operator, 4);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.removeRevokedKey(4);
    }

    /// @dev Lighter refuses, the revocation stays, and anyone asks again later.
    function test_refusedKeyRemovalIsAskedAgain() public {
        _setOperator(operator, 4);
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.changePubKey.selector), "changed"
        );
        vm.prank(admin);
        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(4, false);
        vault.revokeOperator(operator);
        assertFalse(vault.isOperator(operator));

        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(4, false);
        vault.removeRevokedKey(4);
        vm.clearMockedCalls();

        vm.prank(stranger);
        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(4, true);
        vault.removeRevokedKey(4);
        lighter.processAll();
        assertEq(keccak256(lighter.apiKey(vault.lighterAccount(), 4)), keccak256(_ownerless()));
    }

    function test_removeRevokedKeyNotInAWindDown() public {
        _setOperator(operator, 4);
        vm.prank(admin);
        vault.revokeOperator(operator);
        vault.setBaseStatus(Status.WindDown);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.removeRevokedKey(4);
    }

    function test_codecOfAnotherMarketIsRefused() public {
        address wrong = address(new MockCodec(IGedhoMarket(stranger), address(lighter)));
        vm.prank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongMarket.selector, stranger));
        vault.setCodec(wrong);
    }

    function test_setCodec() public {
        MockCodec next = new MockCodec(market, address(lighter));
        vm.expectEmit(address(vault));
        emit IVaultEvents.CodecChanged(address(codec), address(next), address(lighter));
        vm.prank(address(timelock72));
        vault.setCodec(address(next));
        assertEq(vault.codec(), address(next));
    }

    function test_recoverFromTheMainAccountIsRefused() public {
        uint48 account = vault.lighterAccount();
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.NotSubaccount.selector, account));
        vault.recoverFromSubaccount(account, 1e6);
    }

    function test_recoverFromASubaccount() public {
        uint48 sub = lighter.createSubaccount(address(vault));
        lighter.moveBetween(vault.lighterAccount(), sub, 5e6);
        lighter.processAll();
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(0, WithdrawalPurpose.NoTicket, sub, 5e6);
        vault.recoverFromSubaccount(sub, 5e6);
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        assertEq(lighter.getPendingBalance(address(vault), 3), 5e6);
    }

    /// @dev The mock queues the request and drops it when it runs, as an account of someone else.
    function test_recoverFromAnotherOwnerPaysNothing() public {
        usdg.mint(address(this), 10e6);
        usdg.approve(address(lighter), 10e6);
        lighter.deposit(stranger, 3, 0, 10e6);
        uint48 other = lighter.addressToAccountIndex(stranger);
        vault.recoverFromSubaccount(other, 1e6);
        lighter.processAll();
        assertEq(lighter.getPendingBalance(address(vault), 3), 0);
        assertEq(lighter.value(other), 10e6);
    }

    function _setOperator(address account, uint8 slot) private {
        _throughTimelock(
            timelock24, address(vault), abi.encodeCall(vault.setOperator, (account, slot, key))
        );
    }

    function _ownerless() private pure returns (bytes memory) {
        return LighterCommands.ownerlessKey();
    }
}
