// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultDepositsTest is VaultSetup {
    function setUp() public override {
        super.setUp();
        _seed();
    }

    /// @dev Cash of the vault, with the money for it.
    function _setCash(uint256 capital, uint256 boxCash, int256 boxReceivable) private {
        Book memory b = vault.book();
        uint256 balance = usdg.balanceOf(address(vault));
        usdg.mint(address(vault), capital + boxCash);
        vm.prank(address(vault));
        usdg.transfer(stranger, balance);
        (b.capitalCash, b.boxCash, b.boxReceivable) = (capital, boxCash, boxReceivable);
        vault.setBook(b);
    }

    function test_capitalGoesToLighter() public {
        int256 nav = vault.nav();
        vm.expectEmit(address(vault));
        emit IVaultEvents.CollateralDeposited(14e6, 20e6);
        Book memory b = vault.book();
        (b.capitalCash, b.collateral) = (0, 20e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, 0, 20e18, 0);
        vm.prank(stranger);
        assertEq(vault.depositCollateral(), 14e6);

        assertEq(vault.book().capitalCash, 0);
        assertEq(vault.book().collateral, 20e6);
        assertEq(vault.totalSent(), 20e6);
        assertEq(vault.nav(), nav);
        lighter.processAll();
        assertEq(lighter.value(vault.lighterAccount()), 20e6);
        assertEq(usdg.allowance(address(vault), address(lighter)), 0);
    }

    function test_reservedCapitalStays() public {
        vault.setReservedCapital(10e6);
        assertEq(vault.depositCollateral(), 4e6);
        assertEq(vault.book().capitalCash, 10e6);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
        vault.setReservedCapital(11e6);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
    }

    /// @dev The box pays its debt. The collateral does not change.
    function test_debtOfTheBox() public {
        _setCash(0, 20e6, -5e6);
        int256 nav = vault.nav();
        assertEq(vault.depositCollateral(), 5e6);
        assertEq(vault.book().boxCash, 15e6);
        assertEq(vault.book().boxReceivable, 0);
        assertEq(vault.book().collateral, 6e6);
        assertEq(vault.nav(), nav);
    }

    function test_boxWithoutDebtStays() public {
        _setCash(0, 20e6, 3e6);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
    }

    function test_lessThanLighterTakesWaits() public {
        _setCash(1e6 - 1, 0, 0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
        assertEq(vault.book().capitalCash, 1e6 - 1);
        _setCash(1e6, 0, 0);
        assertEq(vault.depositCollateral(), 1e6);
    }

    /// @dev 0.60 of capital and 0.50 of debt are enough together.
    function test_capitalAndDebtTogether() public {
        _setCash(0.6e6, 2e6, -0.5e6);
        assertEq(vault.depositCollateral(), 1.1e6);
        Book memory b = vault.book();
        assertEq(b.capitalCash, 0);
        assertEq(b.collateral, 6.6e6);
        assertEq(b.boxCash, 1.5e6);
        assertEq(b.boxReceivable, 0);
    }

    function test_forbidden() public {
        vault.setDepositForbidden(true);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.NoShort));
        vault.depositCollateral();
    }

    function testFuzz_deposits(uint256 capital, uint256 box, int256 receivable, uint256 reserved)
        public
    {
        capital = bound(capital, 0, 1e12);
        box = bound(box, 0, 1e12);
        receivable = bound(receivable, -int256(box), 1e12);
        reserved = bound(reserved, 0, 1e12);
        _setCash(capital, box, receivable);
        vault.setReservedCapital(reserved);
        int256 nav = vault.nav();
        uint256 expected = (capital > reserved ? capital - reserved : 0)
            + (receivable < 0 ? uint256(-receivable) : 0);
        if (expected < 1e6) {
            vm.expectRevert(IVaultErrors.NothingToDo.selector);
            vault.depositCollateral();
            return;
        }
        assertEq(vault.depositCollateral(), expected);
        Book memory b = vault.book();
        assertEq(vault.nav(), nav);
        assertEq(int256(b.boxCash) + b.boxReceivable, int256(box) + receivable);
        assertEq(usdg.balanceOf(address(vault)), b.capitalCash + b.boxCash);
    }
}
