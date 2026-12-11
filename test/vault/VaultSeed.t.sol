// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoAccess} from "../../src/interfaces/IGedhoControl.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultSeedTest is VaultSetup {
    function setUp() public override {
        super.setUp();
        usdg.mint(admin, 100e6);
        vm.prank(admin);
        usdg.approve(address(vault), 100e6);
    }

    function test_seed() public {
        vm.expectEmit(address(vault));
        emit IVaultEvents.CollateralDeposited(6e6, 6e6);
        vm.prank(admin);
        vault.seed();

        Book memory b;
        b.collateral = 6e6;
        b.capitalCash = 14e6;
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(vault.nav(), 20e6);
        assertEq(vault.sharePrice(), 1e18);
        assertEq(vault.totalSent(), 6e6);
        assertEq(vault.seededAt(), vm.getBlockTimestamp());
        assertEq(uint8(vault.baseStatus()), uint8(Status.NoShort));

        assertEq(usdg.balanceOf(admin), 80e6);
        assertEq(usdg.balanceOf(address(vault)), 14e6);
        assertEq(usdg.allowance(address(vault), address(lighter)), 0);
    }

    /// @dev Other amounts of the market, 50 USD with 10 USD of collateral.
    function test_seedOfAnotherMarket() public {
        terms.seedDeposit = 50e6;
        terms.seedCollateral = 10e6;
        _deployTerms();
        vm.startPrank(admin);
        usdg.approve(address(vault), 100e6);
        vault.seed();
        vm.stopPrank();
        lighter.processAll();
        assertEq(usdg.balanceOf(admin), 50e6);
        assertEq(usdg.balanceOf(address(vault)), 40e6);
        assertEq(lighter.value(vault.lighterAccount()), 10e6);
        assertEq(vault.book().collateral, 10e6);
        assertEq(vault.book().capitalCash, 40e6);
        assertEq(vault.totalSupply(), 50e18);
        assertEq(vault.sharePrice(), 1e18);
    }

    function test_seedSharesAreLocked() public {
        vm.prank(admin);
        vault.seed();
        assertEq(vault.totalSupply(), 20e18);
        assertEq(vault.balanceOf(0x000000000000000000000000000000000000dEaD), 20e18);
        assertEq(vault.balanceOf(admin), 0);
    }

    function test_seedCreatesTheLighterAccount() public {
        vm.prank(admin);
        vault.seed();
        uint48 account = vault.lighterAccount();
        assertGt(account, 0);
        assertEq(account, lighter.addressToAccountIndex(address(vault)));
        lighter.processAll();
        assertEq(lighter.value(account), 6e6);
    }

    /// @dev Somebody can give the vault an account first. It is the same account.
    function test_seedWithAnAccountFromAStranger() public {
        usdg.mint(stranger, 5e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 5e6);
        lighter.deposit(address(vault), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 5e6);
        vm.stopPrank();
        vm.prank(admin);
        vault.seed();
        assertEq(vault.lighterAccount(), lighter.addressToAccountIndex(address(vault)));
        assertEq(vault.totalSent(), 6e6);
        assertEq(vault.nav(), 20e6, "the gift belongs to no book");
    }

    function test_seedIgnoresGifts() public {
        usdg.mint(address(vault), 500e6);
        vm.prank(admin);
        vault.seed();
        assertEq(vault.nav(), 20e6);
        assertEq(vault.sharePrice(), 1e18);
    }

    function test_seedRemembersThePrice() public {
        vm.prank(admin);
        vault.seed();
        Book memory b = vault.book();
        b.asset = unit;
        vault.setBook(b);
        feed.setBroken(true);
        assertEq(vault.nav(), 1620e6);
    }

    function test_seedWithoutChainlink() public {
        feed.setBroken(true);
        vm.prank(admin);
        vault.seed();
        assertEq(vault.nav(), 20e6);
    }

    function test_seedTwiceFails() public {
        vm.startPrank(admin);
        vault.seed();
        vm.expectRevert(IVaultErrors.AlreadySeeded.selector);
        vault.seed();
    }

    function test_onlyAdminSeeds() public {
        vm.prank(stranger);
        vm.expectRevert(IGedhoAccess.NotAdmin.selector);
        vault.seed();
    }

    function test_seedWithoutMoneyFails() public {
        vm.startPrank(admin);
        usdg.transfer(stranger, 100e6 - 19e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, admin, 19e6, 20e6
            )
        );
        vault.seed();
    }
}
