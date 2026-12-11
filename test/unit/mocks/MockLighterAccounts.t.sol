// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {LighterSetup} from "./LighterSetup.sol";

contract MockLighterAccountsTest is LighterSetup {
    function test_subaccountBelongsToTheSameOwner() public {
        uint48 sub = lighter.createSubaccount(address(this));
        uint48[] memory list = lighter.accountsOf(address(this));
        assertEq(list.length, 2);
        assertEq(list[0], account);
        assertEq(list[1], sub);
        assertEq(lighter.addressToAccountIndex(address(this)), account);
    }

    function test_moneyOfASubaccountComesBackToTheOwner() public {
        uint48 sub = lighter.createSubaccount(address(this));
        lighter.moveBetween(account, sub, 100e6);
        assertEq(lighter.value(account), 400e6);
        assertEq(lighter.value(sub), 100e6);

        lighter.withdraw(sub, USDG_ASSET, ROUTE, 100e6);
        lighter.processAll();
        lighter.finishWithdrawals(address(this));
        assertEq(lighter.getPendingBalance(address(this), USDG_ASSET), 100e6);
        assertEq(lighter.depositsCredited(address(this)), 500e6);
    }

    function test_moneyCannotMoveToAnotherOwner() public {
        usdg.mint(address(this), 10e6);
        lighter.deposit(stranger, USDG_ASSET, ROUTE, 10e6);
        uint48 other = lighter.addressToAccountIndex(stranger);
        vm.expectRevert("other owner");
        lighter.moveBetween(account, other, 1e6);
    }

    function test_movingNeedsFreeMargin() public {
        uint48 sub = lighter.createSubaccount(address(this));
        lighter.trade(account, true, 6250, PRICE);
        vm.expectRevert("margin");
        lighter.moveBetween(account, sub, 1);
    }

    function test_giftIsCreditedFromOutside() public {
        lighter.gift(account, 5e6);
        assertEq(lighter.value(account), 505e6);
        assertEq(lighter.depositsCredited(address(this)), 505e6);
    }

    function test_withdrawalNobodyAskedForOnChain() public {
        assertTrue(lighter.withdrawWithKey(account, 50e6));
        assertFalse(lighter.withdrawWithKey(account, 1e6 - 1), "below the minimum of the API");
        assertFalse(lighter.withdrawWithKey(account, 450e6 + 1), "above the free balance");
        assertEq(lighter.withdrawalsExecuted(address(this)), 50e6);
        lighter.finishWithdrawals(address(this));
        assertEq(lighter.getPendingBalance(address(this), USDG_ASSET), 50e6);
    }

    function test_keyWorksUntilItIsReplaced() public {
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        bytes memory other = new bytes(40);
        other[0] = 0x02;
        lighter.signWith(4, key);
        vm.expectRevert(bytes("key"));
        lighter.trade(account, true, 100, PRICE);

        lighter.changePubKey(account, 4, key);
        lighter.processAll();
        (uint256 filled,) = lighter.trade(account, true, 100, PRICE);
        assertEq(filled, 100);

        lighter.changePubKey(account, 5, other); // another slot
        lighter.processAll();
        lighter.trade(account, true, 100, PRICE);
        lighter.changePubKey(account, 4, other);
        lighter.trade(account, true, 100, PRICE); // only queued
        lighter.processAll();

        vm.expectRevert(bytes("key"));
        lighter.trade(account, true, 100, PRICE);
        vm.expectRevert(bytes("key"));
        lighter.placeOrder(account, true, 1000, PRICE);
        vm.expectRevert(bytes("key"));
        lighter.withdrawWithKey(account, 1e6);
        vm.expectRevert(bytes("key"));
        lighter.moveBetween(account, account, 1);
        vm.expectRevert(bytes("key"));
        lighter.setInitialMargin(account, 1000);
    }

    function test_amountsThatDoNotFitAreRefused() public {
        uint48 sub = lighter.createSubaccount(address(this));
        uint256 wrapped = type(uint256).max - 100e6;
        vm.expectPartialRevert(SafeCast.SafeCastOverflowedUintToInt.selector);
        lighter.moveBetween(account, sub, wrapped);
        vm.expectPartialRevert(SafeCast.SafeCastOverflowedUintToInt.selector);
        lighter.withdrawWithKey(account, wrapped);
        usdg.mint(address(this), 2 ** 64);
        vm.expectPartialRevert(SafeCast.SafeCastOverflowedUintDowncast.selector);
        lighter.deposit(address(this), USDG_ASSET, ROUTE, 2 ** 64 + 1e6);
    }

    /// @dev Nothing that happens between accounts makes or loses money.
    function testFuzz_moneyIsKept(uint256 seed) public {
        uint48 sub = lighter.createSubaccount(address(this));
        for (uint256 i; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 amount = seed % 300e6;
            uint48 from = seed >> 200 & 1 == 0 ? account : sub;
            uint48 to = from == account ? sub : account;
            uint256 kind = (seed >> 128) % 4;
            if (kind == 0) {
                if (int256(amount) <= lighter.freeCollateral(from)) {
                    lighter.moveBetween(from, to, amount);
                }
            } else if (kind == 1) {
                lighter.withdrawWithKey(from, amount);
            } else if (kind == 2) {
                lighter.deposit(address(this), USDG_ASSET, uint8(seed >> 210 & 1), amount + 1e6);
                lighter.processAll();
            } else {
                lighter.finishWithdrawals(address(this));
            }
        }
        uint256 total = lighter.exitValue(account) + lighter.exitValue(sub)
            + lighter.getPendingBalance(address(this), USDG_ASSET);
        assertEq(total, lighter.depositsCredited(address(this)));
    }
}
