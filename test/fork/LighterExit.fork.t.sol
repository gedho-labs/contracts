// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";

/// @notice What an account owned by a contract can do when Lighter stops, on the live contract.
/// This test contract is the owner. `stranger` has no account and no permission.
contract LighterExitForkTest is Test {
    uint16 internal constant USDG_ASSET = 3;
    uint8 internal constant ROUTE = 0;
    uint8 internal constant API_KEY_SLOT = 4;
    uint256 internal constant DEADLINE = 14 days;
    address internal constant DESERT_VERIFIER = 0x93c83bdA3A45241729Ce150C1e3677bA7389c0D0;
    bytes4 internal constant STOPPED = 0xa74f50b3; // ZkLighter_DesertModeActive()
    bytes4 internal constant DESERT_ERROR = bytes4(keccak256("ZkLighter_DesertError()"));
    bytes4 internal constant NOT_REGISTERED = 0x240391a0; // AdditionalZkLighter_AccountIsNotRegistered()
    bytes4 internal constant INVALID_KEY = 0x8417106d; // AdditionalZkLighter_Error()

    IZkLighter internal constant LIGHTER = IZkLighter(RobinhoodChain.ZK_LIGHTER);
    IERC20 internal constant USDG = IERC20(RobinhoodChain.USDG);

    address internal stranger = makeAddr("gedho.stranger");
    uint48 internal account;

    function setUp() public {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        vm.prank(address(LIGHTER));
        USDG.transfer(address(this), 1000e6);
        USDG.approve(address(LIGHTER), 1000e6);
        LIGHTER.deposit(address(this), USDG_ASSET, ROUTE, 500e6);
        account = LIGHTER.addressToAccountIndex(address(this));
    }

    function test_firstDepositRegistersTheContract() public view {
        assertGt(account, 0);
        assertEq(USDG.balanceOf(address(this)), 500e6);
    }

    function test_ownerCanSendCommands() public {
        uint64 open = LIGHTER.openPriorityRequestCount();
        LIGHTER.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        LIGHTER.createOrder(account, 0, 0, 400_000, 0, 1);
        LIGHTER.cancelAllOrders(account);
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        LIGHTER.changePubKey(account, API_KEY_SLOT, key);
        assertEq(LIGHTER.openPriorityRequestCount(), open + 4);
    }

    function test_strangerCannotSendCommands() public {
        vm.prank(stranger);
        vm.expectRevert(NOT_REGISTERED);
        LIGHTER.withdraw(account, USDG_ASSET, ROUTE, 1e6);
    }

    function test_zeroKeyIsRefused() public {
        vm.expectRevert(INVALID_KEY);
        LIGHTER.changePubKey(account, API_KEY_SLOT, new bytes(40));
    }

    /// @dev Five little-endian numbers of 63 bits from a hash, so that nobody knows the private key.
    function test_keyWithoutOwnerIsAccepted() public {
        bytes memory key;
        for (uint256 i; i < 5; ++i) {
            uint64 limb = uint64(uint256(keccak256(abi.encode("gedho.lighter.no-owner", i))) >> 193);
            for (uint256 j; j < 8; ++j) {
                key = bytes.concat(key, bytes1(uint8(limb >> (8 * j))));
            }
        }
        uint64 open = LIGHTER.openPriorityRequestCount();
        LIGHTER.changePubKey(account, API_KEY_SLOT, key);
        assertEq(LIGHTER.openPriorityRequestCount(), open + 1);
    }

    function test_commandDeadline() public view {
        assertEq(LIGHTER.PRIORITY_EXPIRATION(), DEADLINE);
    }

    function test_stopNeedsAnExpiredCommand() public {
        LIGHTER.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        // One day short, so that commands already waiting on the live contract do not matter.
        vm.warp(vm.getBlockTimestamp() + DEADLINE - 1 days);
        vm.prank(stranger);
        assertFalse(LIGHTER.activateDesertMode());
        assertFalse(LIGHTER.desertMode());
    }

    function test_anyoneCanStopAfterTheDeadline() public {
        _stop();
        assertTrue(LIGHTER.desertMode());
    }

    function test_commandsEndAfterTheStop() public {
        _stop();
        vm.expectRevert(STOPPED);
        LIGHTER.withdraw(account, USDG_ASSET, ROUTE, 1e6);
        vm.expectRevert(STOPPED);
        LIGHTER.createOrder(account, 0, 0, 400_000, 0, 1);
        vm.expectRevert(STOPPED);
        LIGHTER.deposit(address(this), USDG_ASSET, ROUTE, 1e6);
    }

    function test_malformedProofIsRefused() public {
        _stop();
        vm.prank(stranger);
        vm.expectRevert("wrong proof size");
        LIGHTER.performDesert(account, address(this), USDG_ASSET, 123e6, new bytes(1024));
        assertEq(LIGHTER.getPendingBalance(address(this), USDG_ASSET), 0);
    }

    /// @dev Only the proof is replaced. Everything else is the live contract.
    function test_anyoneCanExitForTheOwnerAndOnlyTheOwnerIsPaid() public {
        _stop();
        vm.mockCall(
            DESERT_VERIFIER, abi.encodeWithSignature("Verify(bytes,uint256[])"), abi.encode(true)
        );

        vm.startPrank(stranger);
        LIGHTER.performDesert(account, address(this), USDG_ASSET, 123e6, "");
        assertEq(LIGHTER.getPendingBalance(address(this), USDG_ASSET), 123e6);

        vm.expectRevert(DESERT_ERROR); // one exit for each account and asset
        LIGHTER.performDesert(account, address(this), USDG_ASSET, 123e6, "");

        LIGHTER.withdrawPendingBalance(address(this), USDG_ASSET, 123e6);
        vm.stopPrank();

        assertEq(USDG.balanceOf(address(this)), 623e6);
        assertEq(USDG.balanceOf(stranger), 0);
    }

    function _stop() private {
        LIGHTER.withdraw(account, USDG_ASSET, ROUTE, 100e6);
        vm.warp(vm.getBlockTimestamp() + DEADLINE);
        vm.prank(stranger);
        assertTrue(LIGHTER.activateDesertMode());
    }
}
