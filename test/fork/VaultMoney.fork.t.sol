// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultFork} from "./VaultFork.sol";

/// @notice Money of the vault with the live Lighter, USDG and Chainlink.
contract VaultMoneyForkTest is VaultFork {
    address internal constant DESERT_VERIFIER = 0x93c83bdA3A45241729Ce150C1e3677bA7389c0D0;

    address internal stranger = makeAddr("gedho.stranger");

    function setUp() public {
        _deployVault();
        uint256 seed = market.terms().seedDeposit;
        vm.prank(address(LIGHTER));
        USDG.transfer(admin, seed);
        vm.startPrank(admin);
        USDG.approve(address(vault), seed);
        vault.seed();
        vm.stopPrank();
    }

    function test_seed() public view {
        assertGt(vault.lighterAccount(), 0);
        assertEq(vault.lighterAccount(), LIGHTER.addressToAccountIndex(address(vault)));
        assertEq(vault.nav(), 20e6);
        assertEq(vault.balanceOf(P.DEAD), 20e18);
        assertEq(USDG.balanceOf(address(vault)), 14e6);
        assertEq(USDG.allowance(address(vault), address(LIGHTER)), 0);
    }

    function test_livePriceIsShown() public {
        Book memory b = vault.book();
        b.asset = 1e18;
        vault.setBook(b);
        (, int256 answer,,,) = IAggregatorV3(vault.market().terms().priceFeed).latestRoundData();
        assertEq(vault.nav(), 20e6 + answer / 100);
    }

    function test_deposit() public {
        uint64 open = LIGHTER.openPriorityRequestCount();
        assertEq(vault.depositCollateral(), 14e6);
        assertEq(LIGHTER.openPriorityRequestCount(), open + 1);
        assertEq(USDG.balanceOf(address(vault)), 0);
        assertEq(USDG.allowance(address(vault), address(LIGHTER)), 0);
    }

    /// @dev The live contract takes one USDG and refuses less. So does the vault.
    function test_smallestDeposit() public {
        vault.setReservedCapital(13e6 + 1);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.depositCollateral();
        vault.setReservedCapital(13e6);
        assertEq(vault.depositCollateral(), 1e6);
    }

    function test_sweep() public {
        vault.applyFunding(uint64(vm.getBlockTimestamp()), 5e6);
        uint64 open = LIGHTER.openPriorityRequestCount();
        assertEq(vault.sweepFunding(), 1);
        assertEq(LIGHTER.openPriorityRequestCount(), open + 1);
    }

    // ---------------------------------------------------------------- settlement

    /// @dev 5 USD of Yield, 2 of them in the vault.
    function _readyToSettle() private {
        vault.depositCollateral();
        vault.applyFunding(uint64(vm.getBlockTimestamp()), 5e6);
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (2e6, 3e6);
        vault.setBook(b);
        vm.prank(address(LIGHTER));
        USDG.transfer(address(vault), 2e6);
        vault.mint(address(series), 100e18);
        vault.setGoodPrice(1600e8);
        vault.setBaseStatus(Status.Normal);
    }

    function test_settlement() public {
        _readyToSettle();
        uint64 open = LIGHTER.openPriorityRequestCount();
        assertGt(series.settle(vault, 1, 5e6), 0);
        assertEq(LIGHTER.openPriorityRequestCount(), open + 1);
        assertEq(USDG.balanceOf(address(series)), 2e6);
        assertEq(vault.ticket(1).amount, 3e6);

        _owe(3e6);
        assertEq(vault.collect(), 3e6);
        assertEq(USDG.balanceOf(address(series)), 5e6);
        assertEq(series.funded(1), 5e6);
        assertEq(vault.seriesTicket(), 0);
    }

    function test_settlementAfterLighterStopped() public {
        _readyToSettle();
        vm.warp(vm.getBlockTimestamp() + LIGHTER.PRIORITY_EXPIRATION());
        assertTrue(LIGHTER.activateDesertMode());
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRefused(1, 3e6);
        series.settle(vault, 1, 5e6);
        assertEq(vault.ticket(1).amount, 3e6);
    }

    /// @dev Too little gas for the live contract fails the whole settlement.
    function test_littleGas() public {
        _readyToSettle();
        // With nothing in the vault, the least is left to do after the request.
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (0, 5e6);
        vault.setBook(b);
        uint64 open = LIGHTER.openPriorityRequestCount();
        uint256 settled;
        for (uint256 gas = 100_000; gas < 1_500_000; gas += 4000) {
            uint256 before = vm.snapshotState();
            try series.settle{gas: gas}(vault, 1, 5e6) {
                ++settled;
                assertEq(LIGHTER.openPriorityRequestCount(), open + 1);
            } catch {}
            vm.revertToState(before);
        }
        assertGt(settled, 0);
    }

    // ---------------------------------------------------------------- arrivals

    function test_nothingToCollect() public {
        assertEq(vault.collect(), 0);
    }

    /// @dev Only the proof is replaced. Lighter owes the vault money, and collect() fetches it.
    function test_collect() public {
        vault.applyFunding(uint64(vm.getBlockTimestamp()), 5e6);
        vault.sweepFunding();
        _owe(5e6);
        assertEq(vault.collect(), 5e6);
        assertEq(vault.book().boxCash, 5e6);
        assertEq(vault.book().boxReceivable, 0);
        assertEq(USDG.balanceOf(address(vault)), 19e6);
        assertEq(LIGHTER.getPendingBalance(address(vault), P.LIGHTER_ASSET_USDG), 0);
    }

    function test_collectAfterAStrangerMadeLighterPay() public {
        vault.applyFunding(uint64(vm.getBlockTimestamp()), 5e6);
        vault.sweepFunding();
        _owe(5e6);
        vm.prank(stranger);
        LIGHTER.withdrawPendingBalance(address(vault), P.LIGHTER_ASSET_USDG, 5e6);
        assertEq(vault.collect(), 5e6);
        assertEq(vault.book().boxCash, 5e6);
    }

    function _owe(uint128 amount) private {
        uint48 account = vault.lighterAccount();
        vm.warp(vm.getBlockTimestamp() + LIGHTER.PRIORITY_EXPIRATION());
        assertTrue(LIGHTER.activateDesertMode());
        vm.mockCall(
            DESERT_VERIFIER, abi.encodeWithSignature("Verify(bytes,uint256[])"), abi.encode(true)
        );
        vm.prank(stranger);
        LIGHTER.performDesert(account, address(vault), P.LIGHTER_ASSET_USDG, amount, "");
        assertEq(LIGHTER.getPendingBalance(address(vault), P.LIGHTER_ASSET_USDG), amount);
    }
}
