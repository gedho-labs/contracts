// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {VaultWindDownSetup} from "./VaultWindDownSetup.sol";

/// @notice While Lighter runs, anyone closes the accounts of the vault and asks for their money.
contract VaultWindDownLighterTest is VaultWindDownSetup {
    address internal operator = makeAddr("gedho.operator");
    uint48 internal account;

    function setUp() public override {
        super.setUp();
        account = vault.lighterAccount();
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        _throughTimelock(
            timelock24, address(vault), abi.encodeCall(vault.setOperator, (operator, 7, key))
        );
        lighter.processAll();
    }

    // ---------------------------------------------------------------- withdraw

    function test_onlyInTheWindDown() public {
        bytes memory forbidden =
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Normal);
        vm.expectRevert(forbidden);
        vault.windDownWithdraw(account, 1e6);
        vm.expectRevert(forbidden);
        vault.windDownClose(account);
    }

    /// @dev Any amount from any account; the money comes to the vault and is shared.
    function test_withdrawAndShare() public {
        _windDown();
        vault.windDownDistribute();
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.windDownWithdraw(account, 0);

        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(0, WithdrawalPurpose.NoTicket, account, 4e6);
        vm.prank(stranger);
        vault.windDownWithdraw(account, 4e6);
        assertEq(vault.tickets(), 0, "no ticket");
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        (uint256 got,) = vault.windDownDistribute();
        assertEq(got, 4e6);
    }

    /// @dev A refusal of Lighter reaches the caller, who can ask for less.
    function test_refusedWithdrawal() public {
        _windDown();
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.withdraw.selector), "too much"
        );
        vm.expectRevert("too much");
        vault.windDownWithdraw(account, 1e12);
    }

    // ---------------------------------------------------------------- close

    function test_closeRemovesKeysCancelsAndCloses() public {
        _windDown();
        vm.expectCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.changePubKey.selector, account, uint8(7)),
            1
        );
        vm.expectCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.cancelAllOrders.selector, account),
            1
        );
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), 1);
        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(7, true);
        vm.prank(stranger);
        vault.windDownClose(account);
    }

    /// @dev Without a fresh Chainlink price the order goes out at twice the last one.
    function test_closeWithoutChainlink() public {
        _windDown();
        feed.setBroken(true);
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), 1);
        vault.windDownClose(account);
    }

    /// @dev Lighter that refuses one command does not stop the others.
    function test_closeGoesOnWhenLighterRefuses() public {
        _windDown();
        vm.mockCallRevert(
            address(lighter), abi.encodeWithSelector(IZkLighter.changePubKey.selector), "no"
        );
        vm.expectCall(address(lighter), abi.encodeWithSelector(IZkLighter.createOrder.selector), 1);
        vm.expectEmit(address(vault));
        emit IVaultEvents.KeyRemovalSent(7, false);
        vault.windDownClose(account);
    }

    function test_closeIsSkippedAfterLighterStopped() public {
        _windDown();
        _lighterStops();
        vm.expectRevert(IVaultErrors.LighterStopped.selector);
        vault.windDownClose(account);
    }
}
