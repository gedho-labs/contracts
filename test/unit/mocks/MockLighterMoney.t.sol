// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IZkLighter} from "../../../src/interfaces/IZkLighter.sol";
import {MockLighter} from "../../mocks/MockLighter.sol";
import {LighterSetup} from "./LighterSetup.sol";

contract MockLighterMoneyTest is LighterSetup {
    function test_firstDepositRegistersTheOwnerAtOnce() public {
        usdg.mint(stranger, 10e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 10e6);
        assertEq(lighter.addressToAccountIndex(stranger), 0);
        lighter.deposit(stranger, USDG_ASSET, ROUTE, 10e6);
        assertGt(lighter.addressToAccountIndex(stranger), 0);
    }

    function test_depositCountsOnlyAfterProcessing() public {
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 100e6);
        assertEq(lighter.value(account), 500e6);
        assertEq(lighter.depositsCredited(address(this)), 500e6);
        lighter.processAll();
        assertEq(lighter.value(account), 600e6);
        assertEq(lighter.depositsCredited(address(this)), 600e6);
    }

    function test_depositBelowOneDollarIsRefused() public {
        vm.expectRevert(MockLighter.AdditionalZkLighter_InvalidDepositAmount.selector);
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 1e6 - 1);
    }

    function test_otherAssetIsRefused() public {
        vm.expectRevert(MockLighter.AdditionalZkLighter_InvalidAssetIndex.selector);
        lighter.deposit(address(this), 1, ROUTE, 10e6);
    }

    function test_moneyOfTheOtherRouteIsNoCollateral() public {
        lighter.deposit(address(this), USDG_ASSET, 1, 100e6);
        lighter.processAll();
        assertEq(lighter.value(account), 500e6);
        assertEq(lighter.account(account).spot, 100e6);
        lighter.withdraw(account, USDG_ASSET, 1, 100e6 + 1);
        lighter.processAll();
        assertFalse(_lastResult().accepted);
        lighter.withdraw(account, USDG_ASSET, 1, 100e6);
        lighter.processAll();
        assertTrue(_lastResult().accepted);
        assertEq(lighter.value(account), 500e6);
    }

    function test_unknownRouteIsRefused() public {
        vm.expectRevert(bytes(""));
        lighter.deposit(address(this), USDG_ASSET, 2, 100e6);
        vm.expectRevert(bytes(""));
        lighter.withdraw(account, USDG_ASSET, 2, 1);
    }

    function test_strangerWithoutAccountCannotSendCommands() public {
        vm.prank(stranger);
        vm.expectRevert(MockLighter.AdditionalZkLighter_AccountIsNotRegistered.selector);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 1e6);
    }

    function test_commandOfAnotherOwnerIsIgnoredWithoutFailure() public {
        usdg.mint(stranger, 10e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 10e6);
        lighter.deposit(stranger, USDG_ASSET, ROUTE, 10e6);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 1e6);
        vm.stopPrank();
        lighter.processAll();
        assertFalse(_lastResult().accepted);
        assertEq(lighter.value(account), 500e6);
    }

    function test_withdrawalTravelsInThreeSteps() public {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 200e6);
        assertEq(lighter.value(account), 500e6, "only queued");
        lighter.processAll();
        assertEq(lighter.value(account), 300e6, "executed");
        assertEq(lighter.withdrawalsExecuted(address(this)), 200e6);
        assertEq(lighter.getPendingBalance(address(this), USDG_ASSET), 0, "not collectable yet");
        lighter.finishWithdrawals(address(this));
        assertEq(lighter.getPendingBalance(address(this), USDG_ASSET), 200e6);

        uint256 before = usdg.balanceOf(address(this));
        vm.prank(stranger);
        lighter.withdrawPendingBalance(address(this), USDG_ASSET, 200e6);
        assertEq(usdg.balanceOf(address(this)), before + 200e6);
        assertEq(usdg.balanceOf(stranger), 0);
    }

    function test_collectingTooMuchOrNothingIsRefused() public {
        vm.expectRevert(MockLighter.ZkLighter_InvalidWithdrawAmount.selector);
        lighter.withdrawPendingBalance(address(this), USDG_ASSET, 1);
        vm.expectRevert(MockLighter.ZkLighter_InvalidWithdrawAmount.selector);
        lighter.withdrawPendingBalance(address(this), USDG_ASSET, 0);
    }

    function test_withdrawalAboveTheFreeBalanceIsIgnored() public {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 500e6 + 1);
        lighter.processAll();
        assertTrue(_lastResult().processed);
        assertFalse(_lastResult().accepted);
        assertEq(lighter.value(account), 500e6);
        assertEq(lighter.withdrawalsExecuted(address(this)), 0);
    }

    /// @dev The short needs half of its value.
    function test_withdrawalAboveTheMarginIsIgnored() public {
        lighter.trade(account, true, 5000, PRICE); // 800 USDG
        lighter.withdraw(account, USDG_ASSET, ROUTE, 100e6 + 1);
        lighter.processAll();
        assertFalse(_lastResult().accepted);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        lighter.processAll();
        assertTrue(_lastResult().accepted);
        assertEq(lighter.freeCollateral(account), 0);
    }

    function test_eventsOfTheLiveContract() public {
        vm.expectEmit(address(lighter));
        emit IZkLighter.Deposit(account, address(this), USDG_ASSET, 1, 10e6);
        lighter.deposit(address(this), USDG_ASSET, 1, 10e6);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 20e6);
        lighter.processAll();
        lighter.finishWithdrawals(address(this));
        vm.expectEmit(address(lighter));
        emit IZkLighter.WithdrawPending(address(this), USDG_ASSET, 20e6);
        lighter.withdrawPendingBalance(address(this), USDG_ASSET, 20e6);
        lighter.cancelAllOrders(account);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.expectEmit(address(lighter));
        emit IZkLighter.DesertMode();
        lighter.activateDesertMode();
    }

    function test_zeroWithdrawalIsRefused() public {
        vm.expectRevert(MockLighter.AdditionalZkLighter_Error.selector);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 0);
    }

    function test_requestsAreProcessedInOrder() public {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 400e6);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 400e6);
        assertEq(lighter.openPriorityRequestCount(), 2);
        lighter.process(1);
        assertTrue(_lastResult().accepted);
        lighter.process(1);
        assertFalse(_lastResult().accepted, "nothing left");
        assertEq(lighter.openPriorityRequestCount(), 0);
    }

    function test_apiKeyIsInstalledAfterProcessing() public {
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        lighter.changePubKey(account, 4, key);
        assertEq(lighter.apiKey(account, 4).length, 0);
        lighter.processAll();
        assertEq(lighter.apiKey(account, 4), key);
    }

    function test_badKeysAreRefused() public {
        vm.expectRevert(MockLighter.AdditionalZkLighter_Error.selector);
        lighter.changePubKey(account, 4, new bytes(40));
        vm.expectRevert(MockLighter.AdditionalZkLighter_Error.selector);
        lighter.changePubKey(account, 4, new bytes(39));
        bytes memory above = new bytes(40);
        for (uint256 i; i < 8; ++i) {
            above[i] = 0xff;
        }
        vm.expectRevert(MockLighter.AdditionalZkLighter_Error.selector);
        lighter.changePubKey(account, 4, above);
        vm.expectRevert(MockLighter.AdditionalZkLighter_Error.selector);
        lighter.changePubKey(account, 255, new bytes(40));
    }

    function test_mockHasTheErrorsOfTheLiveContract() public pure {
        assertEq(MockLighter.ZkLighter_DesertModeActive.selector, bytes4(0xa74f50b3));
        assertEq(
            MockLighter.AdditionalZkLighter_AccountIsNotRegistered.selector, bytes4(0x240391a0)
        );
        assertEq(MockLighter.AdditionalZkLighter_Error.selector, bytes4(0x8417106d));
        assertEq(MockLighter.AdditionalZkLighter_InvalidDepositAmount.selector, bytes4(0xb712c777));
        assertEq(MockLighter.AdditionalZkLighter_InvalidAssetIndex.selector, bytes4(0x93de1b58));
        assertEq(MockLighter.AdditionalZkLighter_InvalidAccountIndex.selector, bytes4(0x49281b50));
        assertEq(MockLighter.ZkLighter_InvalidWithdrawAmount.selector, bytes4(0xbb8f9df5));
        assertEq(MockLighter.ZkLighter_DesertError.selector, bytes4(0xf128b579));
    }
}
