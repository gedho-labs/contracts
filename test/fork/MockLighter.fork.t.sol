// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {MockLighter} from "../mocks/MockLighter.sol";

/// @notice The mock refuses the same calls as the live contract, with the same error.
contract MockLighterForkTest is Test {
    uint16 internal constant USDG_ASSET = 3;
    uint48 internal constant NIL = type(uint48).max;
    address internal constant LIVE = RobinhoodChain.ZK_LIGHTER;

    address internal mock;
    address internal owner = makeAddr("gedho.owner");
    address internal nobody = makeAddr("gedho.nobody");

    function setUp() public {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        IERC20 usdg = IERC20(RobinhoodChain.USDG);
        mock = address(new MockLighter(usdg));
        vm.prank(LIVE);
        usdg.transfer(owner, 100e6);
        vm.startPrank(owner);
        usdg.approve(LIVE, 50e6);
        usdg.approve(mock, 50e6);
        vm.stopPrank();
    }

    function _same(address sender, bytes memory data) private {
        vm.prank(sender);
        (bool liveOk, bytes memory live) = LIVE.call(data);
        vm.prank(sender);
        (bool mockOk, bytes memory mocked) = mock.call(data);
        assertEq(liveOk, mockOk, "accepted");
        if (!liveOk) assertEq(live, mocked, "error");
    }

    function _commands(address sender) private {
        bytes memory good = new bytes(40);
        good[0] = 0x01;
        bytes memory above = new bytes(40);
        for (uint256 i; i < 8; ++i) {
            above[i] = 0xff;
        }
        uint48 index = IZkLighter(LIVE).addressToAccountIndex(sender);
        if (index == 0) index = 1000;
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (index, 4, good)));
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (index, 4, above)));
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (index, 4, new bytes(40))));
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (index, 4, new bytes(39))));
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (index, 255, good)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 0, 0, 1, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 1, 1, 1, 1, 0)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 0, 1, 0, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 0, 1, 1, 2, 1)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 0, 1, 1, 0, 2)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 255, 1, 1, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (index, 256, 1, 1, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.createOrder, (NIL, 255, 1, 0, 2, 2)));
        _same(sender, abi.encodeCall(IZkLighter.cancelAllOrders, (NIL)));
        _same(sender, abi.encodeCall(IZkLighter.changePubKey, (NIL, 4, good)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (NIL, 60, 0, 0)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, 60, 0, 0)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 0, 2 ** 60 - 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 0, 2 ** 60)));
        _same(sender, abi.encodeCall(IZkLighter.withdrawPendingBalance, (sender, 1, 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdrawPendingBalance, (sender, 60, 1)));
        _same(sender, abi.encodeCall(IZkLighter.cancelAllOrders, (index)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 0, 0)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, 60, 0, 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 1, 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdraw, (index, USDG_ASSET, 2, 1)));
        _same(sender, abi.encodeCall(IZkLighter.withdrawPendingBalance, (sender, USDG_ASSET, 0)));
        _same(sender, abi.encodeCall(IZkLighter.withdrawPendingBalance, (sender, USDG_ASSET, 1)));
        if (!IZkLighter(LIVE).desertMode()) {
            // Afterwards the live contract checks a proof first.
            _same(
                sender, abi.encodeCall(IZkLighter.performDesert, (index, sender, USDG_ASSET, 1, ""))
            );
        }
    }

    function test_commandsWithoutAnAccount() public {
        _commands(nobody);
    }

    function test_commandsWithAnAccount() public {
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 10e6)));
        _commands(owner);
    }

    function test_deposits() public {
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 1e6)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 1e6 - 1)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, 60, 0, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 1, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 2, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (address(0), USDG_ASSET, 0, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (address(0), USDG_ASSET, 0, 1)));
        _same(owner, abi.encodeCall(IZkLighter.deposit, (address(0), 60, 0, 1)));
    }

    function test_stopIsNotPossibleNow() public {
        _same(owner, abi.encodeCall(IZkLighter.activateDesertMode, ()));
        assertFalse(IZkLighter(mock).desertMode());
    }

    /// @dev The public data of a request, without the account numbers, which differ.
    function _pubData(address target, bytes memory data) private returns (bytes memory) {
        vm.recordLogs();
        vm.prank(owner);
        (bool ok,) = target.call(data);
        assertTrue(ok);
        bytes32 topic = IZkLighter.NewPriorityRequest.selector;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != topic) continue;
            (,, uint8 kind, bytes memory p,) =
                abi.decode(logs[i].data, (address, uint64, uint8, bytes, uint64));
            assertEq(uint8(p[0]), kind, "type");
            uint256 end = kind == 61 ? 7 : 13;
            for (uint256 j = 1; j < end; ++j) {
                p[j] = 0;
            }
            return p;
        }
        revert("no request");
    }

    function _samePubData(bytes memory data) private {
        assertEq(_pubData(LIVE, data), _pubData(mock, data));
    }

    function test_publicData() public {
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        _samePubData(abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 10e6)));
        _samePubData(abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 1, 10e6)));
        _samePubData(abi.encodeCall(IZkLighter.createOrder, (7, 0, 5, 9, 0, 1)));
        _samePubData(abi.encodeCall(IZkLighter.createOrder, (7, 300, 5, 9, 1, 0)));
        _samePubData(abi.encodeCall(IZkLighter.cancelAllOrders, (7)));
        _samePubData(abi.encodeCall(IZkLighter.withdraw, (7, USDG_ASSET, 1, 5)));
        _samePubData(abi.encodeCall(IZkLighter.changePubKey, (7, 4, key)));
    }

    function test_afterTheStop() public {
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.cancelAllOrders, (1000)));
        vm.warp(vm.getBlockTimestamp() + 14 days);
        _same(owner, abi.encodeCall(IZkLighter.activateDesertMode, ()));
        assertTrue(IZkLighter(LIVE).desertMode());
        assertTrue(IZkLighter(mock).desertMode());
        _commands(owner);
        bytes[] memory one = new bytes[](1);
        _same(owner, abi.encodeCall(IZkLighter.deposit, (owner, USDG_ASSET, 0, 10e6)));
        _same(owner, abi.encodeCall(IZkLighter.performDesert, (1000, nobody, USDG_ASSET, 1, "")));
        _same(
            owner,
            abi.encodeCall(IZkLighter.cancelOutstandingDepositsForDesertMode, (0, new bytes[](0)))
        );
        _same(
            owner,
            abi.encodeCall(
                IZkLighter.cancelOutstandingDepositsForDesertMode, (type(uint64).max, one)
            )
        );
        _same(
            owner,
            abi.encodeCall(IZkLighter.cancelOutstandingDepositsForDesertMode, (1, new bytes[](2)))
        );
        _same(owner, abi.encodeCall(IZkLighter.cancelOutstandingDepositsForDesertMode, (1, one)));
    }
}
