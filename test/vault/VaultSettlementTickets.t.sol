// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Vm} from "forge-std/Vm.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, WithdrawalPurpose, WithdrawalTicket} from "../../src/types/GedhoTypes.sol";
import {VaultSettlementSetup} from "./VaultSettlement.t.sol";

/// @notice Takes every command, for a lot of gas.
contract HeavyTarget {
    uint256 public accepted;

    fallback() external {
        uint256 start = gasleft();
        while (start - gasleft() < 400_000) {}
        ++accepted;
    }
}

/// @notice Yield that is partly at Lighter when the series is settled.
contract VaultSettlementTicketsTest is VaultSettlementSetup {
    function _checkTicket(uint256 id, WithdrawalPurpose purpose, uint256 amount) private view {
        WithdrawalTicket memory t = vault.ticket(id);
        assertEq(uint8(t.purpose), uint8(purpose));
        assertEq(t.amount, amount);
    }

    function _expectAsk(uint256 amount, uint64 times) private {
        vm.expectCall(
            address(codec),
            abi.encodeCall(ILighterCodec.withdraw, (vault.lighterAccount(), amount)),
            times
        );
    }

    /// @dev One sweep for each part of the box.
    function _sweep(uint256[3] memory parts) private {
        _setCash(0, 0);
        Book memory b = vault.book();
        int256 all = b.boxReceivable;
        b.boxReceivable = 0;
        for (uint256 i; i < parts.length; ++i) {
            if (parts[i] == 0) continue;
            b.boxReceivable += int256(parts[i]);
            vault.setBook(b);
            vault.sweepFunding();
        }
        b.boxReceivable = all;
        vault.setBook(b);
    }

    // ---------------------------------------------------------------- a new ticket

    function test_restIsAskedFromLighter() public {
        _setCash(25e6, 10e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(1, WithdrawalPurpose.SeriesPayment, 1, 5e6);
        _expectAsk(5e6, 1);
        _settle(40e6);
        assertEq(series.funded(1), 35e6);
        assertEq(vault.seriesTicket(), 1);
        _checkTicket(1, WithdrawalPurpose.SeriesPayment, 5e6);
        assertEq(vault.ticket(1).ref, 1);
        _checkBook(0, 0.08e6, 0, 10_020e6);

        lighter.processAll();
        assertEq(lighter.withdrawalsExecuted(address(vault)), 5e6);
    }

    function test_nothingInTheVault() public {
        _setCash(0, 0);
        _settle(40e6);
        assertEq(series.payments(), 0);
        _checkTicket(1, WithdrawalPurpose.SeriesPayment, 40e6);
    }

    function test_smallestRest() public {
        _setCash(40e6 - 1, 0);
        _expectAsk(1, 1);
        _settle(40e6);
        assertEq(series.funded(1), 40e6 - 1);
        _checkTicket(1, WithdrawalPurpose.SeriesPayment, 1);
    }

    function test_noTicketWhenAllIsThere() public {
        _setCash(40e6, 0);
        _settle(40e6);
        assertEq(vault.seriesTicket(), 0);
        assertEq(vault.ticket(1).amount, 0);
    }

    // ---------------------------------------------------------------- open sweeps

    function test_openSweepBecomesPayment() public {
        _sweep([uint256(40.08e6), 0, 0]);
        assertEq(vault.sweepsOpen(), 40.08e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRequested(2, WithdrawalPurpose.SeriesPayment, 1, 40e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketConverted(1, 2, 40e6);
        _expectAsk(40e6, 0);
        _settle(40e6);
        _checkTicket(1, WithdrawalPurpose.FundingSweep, 0.08e6);
        _checkTicket(2, WithdrawalPurpose.SeriesPayment, 40e6);
        assertEq(vault.sweepsOpen(), 0.08e6);
        _checkBook(0, 0.08e6, 0, 10_020e6);
    }

    function test_sweepsAndANewRequest() public {
        _sweep([uint256(10e6), 20e6, 0]);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketConverted(1, 3, 10e6);
        vm.expectEmit(address(vault));
        emit IVaultEvents.TicketConverted(2, 3, 20e6);
        _expectAsk(10e6, 1);
        _settle(40e6);
        _checkTicket(1, WithdrawalPurpose.FundingSweep, 0);
        _checkTicket(2, WithdrawalPurpose.FundingSweep, 0);
        _checkTicket(3, WithdrawalPurpose.SeriesPayment, 40e6);
        assertEq(vault.sweepsOpen(), 0);
    }

    function test_oldestSweepFirst() public {
        _sweep([uint256(15e6), 15e6, 10.08e6]);
        _settle(20e6);
        _checkTicket(1, WithdrawalPurpose.FundingSweep, 0);
        _checkTicket(2, WithdrawalPurpose.FundingSweep, 10e6);
        _checkTicket(3, WithdrawalPurpose.FundingSweep, 10.08e6);
        _checkTicket(4, WithdrawalPurpose.SeriesPayment, 20e6);
        assertEq(vault.sweepsOpen(), 20.08e6);
    }

    function test_onlyTheOpenPartOfASweep() public {
        _sweep([uint256(20e6), 20.08e6, 0]);
        usdg.mint(address(vault), 12e6);
        vault.collect();
        _checkBook(12e6, 28.08e6, 0, 10_020e6);
        _settle(22e6);
        WithdrawalTicket memory t = vault.ticket(1);
        assertEq(t.amount, 12e6);
        assertEq(t.received, 12e6);
        _checkTicket(2, WithdrawalPurpose.FundingSweep, 18.08e6);
        _checkTicket(3, WithdrawalPurpose.SeriesPayment, 10e6);
        assertEq(series.funded(1), 12e6);
    }

    /// @dev The vault owns what the capital took over, so it needs no sweep for it.
    function test_sweepStaysWhenTheCapitalPays() public {
        _sweep([uint256(40.08e6), 0, 0]);
        Book memory b = vault.book();
        b.capitalCash = 40e6;
        vault.setBook(b);
        usdg.mint(address(vault), 40e6);
        _settle(40e6);
        _checkTicket(1, WithdrawalPurpose.FundingSweep, 40.08e6);
        assertEq(vault.sweepsOpen(), 40.08e6);
        _checkBook(0, 0.08e6, 0, 10_060e6);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.sweepFunding();
    }

    /// @dev Tickets of the capital are no part of the box, wherever they stand.
    function test_capitalTicketsAreNotTaken() public {
        vault.openCapitalTicket(7e6);
        _sweep([uint256(10e6), 0, 0]);
        vault.openCapitalTicket(8e6);
        _expectAsk(30e6, 1);
        _settle(40e6);
        _checkTicket(1, WithdrawalPurpose.Capital, 7e6);
        _checkTicket(2, WithdrawalPurpose.FundingSweep, 0);
        _checkTicket(3, WithdrawalPurpose.Capital, 8e6);
        _checkTicket(4, WithdrawalPurpose.SeriesPayment, 40e6);
    }

    /// @dev Sweeps that nobody collected for a whole series of 720 hours.
    function test_manySweeps() public {
        _setCash(0, 0);
        Book memory b = vault.book();
        b.boxReceivable = 0;
        for (uint256 i; i < 720; ++i) {
            b.boxReceivable += 1e6;
            vault.setBook(b);
            vault.sweepFunding();
        }
        vm.cool(address(vault));
        uint256 gas = gasleft();
        series.settle(vault, 1, 720e6);
        gas -= gasleft();
        assertLt(gas, 24_000_000, "a block has 32 million");
        assertEq(vault.sweepsOpen(), 0);
        _checkTicket(721, WithdrawalPurpose.SeriesPayment, 720e6);
    }

    /// @dev Nothing is left of a sweep that another settlement took, even when it cannot leave the list.
    function test_emptySweepIsNotTakenAgain() public {
        vault.openCapitalTicket(7e6);
        _sweep([uint256(10e6), 0, 0]);
        _settle(10e6);
        usdg.mint(address(vault), 10e6);
        vault.collect();
        assertEq(vault.seriesTicket(), 0);

        vm.recordLogs();
        series.settle(vault, 2, 5e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], IVaultEvents.TicketConverted.selector);
        }
        _checkTicket(4, WithdrawalPurpose.SeriesPayment, 5e6);
    }

    /// @dev The older ticket before an empty sweep still gets its money, and the empty one nothing.
    function test_ticketsAroundAnEmptySweep() public {
        vault.openCapitalTicket(7e6);
        _sweep([uint256(10e6), 0, 0]);
        _settle(10e6);
        vault.sweepFunding();
        usdg.mint(address(vault), 10e6 + 8e6);
        vm.recordLogs();
        assertEq(vault.collect(), 18e6);
        assertEq(vault.ticket(1).received, 7e6);
        assertEq(vault.ticket(2).received, 0);
        assertEq(vault.ticket(4).received, 1e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fills;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IVaultEvents.TicketFilled.selector) ++fills;
        }
        assertEq(fills, 3, "series, capital, new sweep");
    }

    /// @dev Empty sweeps at the start of the list do not hold up the money behind them.
    function test_emptySweepsLeaveTheList() public {
        _setCash(0, 0);
        Book memory b = vault.book();
        b.boxReceivable = 0;
        uint256 count = P.MAX_TICKETS_FILLED + 1;
        for (uint256 i; i < count; ++i) {
            b.boxReceivable += 1e6;
            vault.setBook(b);
            vault.sweepFunding();
        }
        series.settle(vault, 1, count * 1e6);
        vault.setWithdrawalsExecuted(count * 1e6 + 3e6);
        usdg.mint(address(vault), count * 1e6 + 3e6);
        assertEq(vault.collect(), count * 1e6 + 3e6);
        assertEq(vault.book().capitalCash, 3e6);
    }

    // ---------------------------------------------------------------- Lighter refuses

    function test_settlementGoesOnWhenLighterRefuses() public {
        _setCash(25e6, 0);
        bytes4 withdraw = IZkLighter.withdraw.selector;
        vm.mockCallRevert(address(lighter), abi.encodeWithSelector(withdraw), "changed");
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRefused(1, 15e6);
        uint256 burned = _settle(40e6);
        assertEq(burned, uint256(40e36) / 1.004e18 + 1);
        assertEq(series.funded(1), 25e6);
        assertEq(vault.seriesTicket(), 1);
        _checkTicket(1, WithdrawalPurpose.SeriesPayment, 15e6);
        _checkBook(0, 0.08e6, 0, 10_020e6);
    }

    function test_settlementAfterLighterStopped() public {
        _sweep([uint256(5e6), 0, 0]);
        vm.warp(vm.getBlockTimestamp() + lighter.PRIORITY_EXPIRATION());
        assertTrue(lighter.activateDesertMode());
        vm.expectEmit(address(vault));
        emit IVaultEvents.WithdrawalRefused(2, 35e6);
        _settle(40e6);
        _checkTicket(2, WithdrawalPurpose.SeriesPayment, 40e6);
    }

    function test_noRefusalWhenLighterTakesIt() public {
        _setCash(25e6, 0);
        vm.recordLogs();
        _settle(40e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(logs.length, 0);
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], IVaultEvents.WithdrawalRefused.selector);
        }
    }

    function test_codecThatMisbehavesStopsIt() public {
        _setCash(25e6, 0);
        codec.setTarget(address(usdg));
        vm.expectRevert(IVaultErrors.CodecMisbehaved.selector);
        series.settle(vault, 1, 40e6);
        codec.setTarget(address(lighter));
        _settle(40e6);
    }

    /// @dev Nobody can make the request fail by leaving too little gas for it: the rest of the call needs
    /// more than what is left then.
    function test_littleGasDoesNotMakeLighterRefuse() public {
        _setCash(0, 0);
        uint64 open = lighter.openPriorityRequestCount();
        uint256 refusals;
        uint256 settled;
        for (uint256 gas = 30_000; gas < 1_200_000; gas += 1000) {
            uint256 before = vm.snapshotState();
            try series.settle{gas: gas}(vault, 1, 40e6) {
                ++settled;
                if (lighter.openPriorityRequestCount() == open) ++refusals;
            } catch {}
            vm.revertToState(before);
        }
        assertGt(settled, 0);
        assertEq(refusals, 0);
    }

    /// @dev Also when Lighter needs several times what it needs now.
    function test_littleGasWithAHeavyLighter() public {
        _setCash(0, 0);
        HeavyTarget target = new HeavyTarget();
        codec.setTarget(address(target));
        uint256 settled;
        for (uint256 gas = 400_000; gas < 1_000_000; gas += 2000) {
            uint256 before = vm.snapshotState();
            try series.settle{gas: gas}(vault, 1, 40e6) {
                ++settled;
                assertEq(target.accepted(), 1);
            } catch {}
            vm.revertToState(before);
        }
        assertGt(settled, 0);
    }

    // ---------------------------------------------------------------- any money

    /// @dev The box in the vault, the capital, the oldest sweeps, and then a new request.
    function testFuzz_orderOfThePayment(
        uint256 boxCash,
        uint256 capital,
        uint256[3] memory sweeps,
        uint256 notSwept,
        uint256 pay
    ) public {
        boxCash = bound(boxCash, 0, 50e6);
        capital = bound(capital, 0, 50e6);
        uint256 atLighter;
        for (uint256 i; i < 3; ++i) {
            sweeps[i] = bound(sweeps[i], 1e6, 20e6);
            atLighter += sweeps[i];
        }
        _sweep(sweeps);
        atLighter += notSwept = bound(notSwept, 0, 30e6);
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (boxCash, int256(atLighter));
        b.capitalCash = capital;
        vault.setBook(b);
        usdg.mint(address(vault), boxCash + capital);
        pay = bound(pay, 0, boxCash + atLighter);
        _settle(pay);

        uint256 left = pay - _min(pay, boxCash);
        uint256 fromCapital = _min(left, capital);
        left -= fromCapital;
        assertEq(series.funded(1), pay - left);
        _checkTicket(left == 0 ? 0 : 4, WithdrawalPurpose.SeriesPayment, left);
        uint256 atLighterAfter = atLighter - (pay - _min(pay, boxCash));
        _checkBook(
            boxCash - _min(pay, boxCash),
            int256(atLighterAfter),
            capital - fromCapital,
            b.collateral + int256(fromCapital)
        );
        uint256 asked = sweeps[0] + sweeps[1] + sweeps[2];
        uint256 open;
        for (uint256 i; i < 3; ++i) {
            uint256 part = _min(left, sweeps[i]);
            left -= part;
            _checkTicket(i + 1, WithdrawalPurpose.FundingSweep, sweeps[i] - part);
            open += sweeps[i] - part;
        }
        assertEq(vault.sweepsOpen(), open);
        lighter.processAll();
        assertEq(lighter.withdrawalsExecuted(address(vault)), asked + left, "asked from Lighter");
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
