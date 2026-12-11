// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Vm} from "forge-std/Vm.sol";

import {MockLighter} from "../../mocks/MockLighter.sol";
import {LighterSetup} from "./LighterSetup.sol";

/// @notice The same steps as the fork test of the live contract, plus what only a mock can show.
contract MockLighterStopTest is LighterSetup {
    function _stop() private {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.prank(stranger);
        assertTrue(lighter.activateDesertMode());
    }

    function test_stopNeedsAnExpiredCommand() public {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertFalse(lighter.activateDesertMode(), "nothing is waiting");
        lighter.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        vm.warp(vm.getBlockTimestamp() + 14 days - 1);
        assertFalse(lighter.activateDesertMode());
        vm.warp(vm.getBlockTimestamp() + 1);
        assertTrue(lighter.activateDesertMode());
        assertTrue(lighter.desertMode());
    }

    function test_processedCommandDoesNotCount() public {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        lighter.processAll();
        vm.warp(vm.getBlockTimestamp() + 14 days);
        assertFalse(lighter.activateDesertMode());
    }

    function test_commandsEndAfterTheStop() public {
        _stop();
        bytes4 stopped = MockLighter.ZkLighter_DesertModeActive.selector;
        vm.expectRevert(stopped);
        lighter.withdraw(account, USDG_ASSET, ROUTE, 1e6);
        vm.expectRevert(stopped);
        lighter.createOrder(account, 0, 0, 400_000, 0, 1);
        vm.expectRevert(stopped);
        lighter.cancelAllOrders(account);
        vm.expectRevert(stopped);
        lighter.changePubKey(account, 4, new bytes(40));
        vm.expectRevert(stopped);
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 1e6);
        vm.expectRevert("stopped");
        lighter.process(1);
        vm.expectRevert("stopped");
        lighter.settleFunding(1);
        vm.expectRevert("stopped");
        lighter.trade(account, true, 1, 1);
        vm.expectRevert("stopped");
        lighter.finishWithdrawals(address(this));
        vm.expectRevert("stopped");
        lighter.withdrawWithKey(account, 1e6);
        vm.expectRevert("stopped");
        lighter.deleverage(account, 1, PRICE);
        vm.expectRevert("stopped");
        lighter.placeOrder(account, true, 1000, PRICE);
        vm.expectRevert("stopped");
        lighter.takeOrder(account);
        vm.expectRevert("stopped");
        lighter.setInitialMargin(account, 1000);
        vm.expectRevert("stopped");
        lighter.createSubaccount(address(this));
        vm.expectRevert("stopped");
        lighter.gift(account, 1);
    }

    /// @dev Money cannot move to an account that can still be exited.
    function test_moneyIsPaidOnce() public {
        uint48 sub = lighter.createSubaccount(address(this));
        _stop();
        lighter.performDesert(account, address(this), USDG_ASSET, 500e6, "");
        vm.expectRevert("stopped");
        lighter.moveBetween(account, sub, 500e6);
        assertEq(lighter.exitValue(sub), 0);
    }

    function test_exitOfAnotherOwnerIsRefused() public {
        usdg.mint(address(this), 10e6);
        lighter.deposit(stranger, USDG_ASSET, ROUTE, 10e6);
        lighter.processAll();
        _stop();
        vm.expectRevert(MockLighter.ZkLighter_DesertError.selector);
        lighter.performDesert(account, stranger, USDG_ASSET, 500e6, "");
    }

    /// @dev A position below zero does not take money that already left it.
    function test_exitHasAllParts() public {
        lighter.deposit(address(this), USDG_ASSET, 1, 30e6);
        lighter.processAll();
        lighter.withdraw(account, USDG_ASSET, ROUTE, 200e6);
        lighter.processAll();
        lighter.trade(account, true, 3000, PRICE);
        lighter.setPrice(400_000);
        assertLt(lighter.value(account), 0);
        _stop();
        assertEq(lighter.exitValue(account), 230e6);
    }

    function test_anyoneCanExitForTheOwnerAndOnlyTheOwnerIsPaid() public {
        _stop();
        uint256 before = usdg.balanceOf(address(this));
        vm.startPrank(stranger);
        lighter.performDesert(account, address(this), USDG_ASSET, 500e6, "");
        vm.expectRevert(MockLighter.ZkLighter_DesertError.selector);
        lighter.performDesert(account, address(this), USDG_ASSET, 500e6, "");
        lighter.withdrawPendingBalance(address(this), USDG_ASSET, 500e6);
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(this)), before + 500e6);
        assertEq(usdg.balanceOf(stranger), 0);
    }

    function test_exitNeedsTheRightAmountOwnerAndAStop() public {
        bytes4 bad = MockLighter.ZkLighter_DesertError.selector;
        vm.expectRevert(bad);
        lighter.performDesert(account, address(this), USDG_ASSET, 500e6, "");
        _stop();
        vm.expectRevert(bad);
        lighter.performDesert(account, address(this), USDG_ASSET, 500e6 + 1, "");
        vm.expectRevert(bad);
        lighter.performDesert(account, stranger, USDG_ASSET, 500e6, "");
        vm.expectRevert(bad);
        lighter.performDesert(account, address(this), 1, 500e6, "");
    }

    function test_exitPaysTheProfitOrLossOfThePosition() public {
        lighter.trade(account, true, 6250, PRICE);
        lighter.setPrice(180_000);
        _stop();
        assertEq(lighter.exitValue(account), 375e6);
    }

    /// @dev The position ends with the last price of Lighter, whatever ETH does later.
    function test_priceAfterTheStopChangesNothing() public {
        lighter.trade(account, true, 6250, PRICE);
        _stop();
        lighter.setPrice(180_000);
        assertEq(lighter.exitValue(account), 500e6);
        lighter.setPrice(140_000);
        assertEq(lighter.exitValue(account), 500e6);
    }

    function test_exitIsNeverNegative() public {
        lighter.trade(account, true, 6250, PRICE);
        lighter.setPrice(260_000);
        _stop();
        assertEq(lighter.exitValue(account), 0);
    }

    function test_withdrawalThatNeverFinishedIsPartOfTheExit() public {
        lighter.withdraw(account, USDG_ASSET, ROUTE, 200e6);
        lighter.processAll();
        _stop();
        assertEq(lighter.value(account), 300e6);
        assertEq(lighter.exitValue(account), 500e6);
    }

    function test_depositThatWasNeverProcessedComesBack() public {
        bytes[] memory pubData = new bytes[](2);
        vm.recordLogs();
        lighter.withdraw(account, USDG_ASSET, ROUTE, 50e6);
        pubData[0] = _queued();
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 70e6);
        pubData[1] = _queued();
        bytes4 bad = MockLighter.ZkLighter_DesertError.selector;
        vm.expectRevert(bad);
        lighter.cancelOutstandingDepositsForDesertMode(2, pubData);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        lighter.activateDesertMode();

        vm.expectRevert(bad);
        lighter.cancelOutstandingDepositsForDesertMode(2, new bytes[](2));
        vm.expectRevert(bad);
        lighter.cancelOutstandingDepositsForDesertMode(1, pubData);
        vm.expectRevert(bad);
        lighter.cancelOutstandingDepositsForDesertMode(0, new bytes[](0));
        vm.expectRevert(bad);
        lighter.cancelOutstandingDepositsForDesertMode(3, new bytes[](3));

        vm.prank(stranger);
        lighter.cancelOutstandingDepositsForDesertMode(2, pubData);
        // The withdrawal was never executed, so only the deposit comes back.
        assertEq(lighter.getPendingBalance(address(this), USDG_ASSET), 70e6);
        assertEq(lighter.openPriorityRequestCount(), 0);
        assertEq(lighter.exitValue(account), 500e6, "not counted twice");
    }

    /// @dev The public data of the request that was just queued, from its event.
    function _queued() private returns (bytes memory pubData) {
        bytes32 topic = keccak256("NewPriorityRequest(address,uint64,uint8,bytes,uint64)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                (,,, pubData,) = abi.decode(logs[i].data, (address, uint64, uint8, bytes, uint64));
            }
        }
    }
}
