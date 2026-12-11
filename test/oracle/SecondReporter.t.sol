// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {IGedhoAccess, IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {Report, Status} from "../../src/types/GedhoTypes.sol";
import {OracleSetup} from "./OracleSetup.sol";

/// @notice The second reporter is replaced only through the 24 hour timelock, which the guardian can
/// cancel.
contract SecondReporterTest is OracleSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    address internal next = makeAddr("gedho.next.reporter");

    function _replace(address reporter) internal {
        vm.prank(address(timelock24));
        oracle.setSecondReporter(reporter);
    }

    function test_replacedAfter24Hours() public {
        bytes memory data = abi.encodeCall(IReportOracle.setSecondReporter, (next));
        _schedule(timelock24, address(oracle), data);
        vm.warp(block.timestamp + 24 hours - 1);
        vm.expectPartialRevert(TimelockController.TimelockUnexpectedOperationState.selector);
        _execute(timelock24, address(oracle), data);
        assertEq(oracle.secondReporter(), reporter);

        vm.warp(block.timestamp + 1);
        vm.expectEmit(address(oracle));
        emit IReportOracle.SecondReporterChanged(reporter, next);
        _execute(timelock24, address(oracle), data);
        assertEq(oracle.secondReporter(), next);
    }

    function test_guardianCancelsAReplacement() public {
        bytes memory data = abi.encodeCall(IReportOracle.setSecondReporter, (next));
        bytes32 id = _schedule(timelock24, address(oracle), data);
        vm.prank(guardian);
        timelock24.cancel(id);
        vm.warp(block.timestamp + 24 hours);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        _execute(timelock24, address(oracle), data);
        assertEq(oracle.secondReporter(), reporter);
    }

    function test_noOneElseReplacesIt() public {
        address[7] memory others = [
            admin, guardian, address(timelock72), address(timelock7d), operator, reporter, stranger
        ];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(IGedhoAccess.NotTimelock.selector);
            oracle.setSecondReporter(next);
        }
        assertEq(oracle.secondReporter(), reporter);
    }

    function test_zeroAndAnOperatorAreRefused() public {
        vm.startPrank(address(timelock24));
        vm.expectRevert(IGedhoControl.ZeroAddress.selector);
        oracle.setSecondReporter(address(0));
        vm.expectRevert(IReportOracle.SameReporter.selector);
        oracle.setSecondReporter(operator);
        vm.stopPrank();
        assertEq(oracle.secondReporter(), reporter);
    }

    /// @dev The old reporter already sent the report; only the new one completes it.
    function test_reportOfTheOldReporterNoLongerCounts() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        _submit(reporter, r);
        _replace(next);
        _submit(operator, r);
        assertEq(oracle.lastNumber(), 0);

        vm.prank(reporter);
        vm.expectRevert(IReportOracle.NotReporter.selector);
        oracle.submit(r);
        _submit(next, r);
        assertEq(oracle.lastNumber(), 1);
    }

    function test_replacementWithdrawsTheApproval() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        r.shortSize -= r.shortSize / 100 / lot * lot;
        r.cash -= 100e6;
        _expectHeld(r, 1 << 3 | 1 << 6);
        bytes32 reportHash = keccak256(abi.encode(r));
        vm.prank(admin);
        oracle.approveExceptional(reportHash, 0);

        vm.expectEmit(address(oracle));
        emit IReportOracle.ExceptionalReportWithdrawn(1, reportHash);
        _replace(next);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.NotHeld.selector, reportHash));
        oracle.executeExceptional(r);
    }

    function test_oldReportDoesNotReturnWithTheSameReporter() public {
        vm.warp(NEXT + 1 minutes);
        Report memory r = _hourly(NEXT);
        _submit(reporter, r);
        _replace(next);
        _replace(reporter);
        assertEq(oracle.submitted(1).number, 0);
        _submit(operator, r);
        assertEq(oracle.lastNumber(), 0);
        _submit(reporter, r);
        assertEq(oracle.lastNumber(), 1);
    }

    /// @dev It moves no money, so neither a pause nor the wind-down stops it.
    function test_replacedDuringAPauseAndTheWindDown() public {
        vm.prank(guardian);
        control.pause();
        _replace(next);
        assertEq(oracle.secondReporter(), next);
        vault.setBaseStatus(Status.WindDown);
        _replace(reporter);
        assertEq(oracle.secondReporter(), reporter);
    }

    /// @dev Both changes may wait in the timelock together; whichever runs second is refused.
    function test_secondReporterCannotBecomeAnOperator() public {
        bytes memory operatorCall = abi.encodeCall(vault.setOperator, (next, 4, new bytes(40)));
        bytes memory reporterCall = abi.encodeCall(IReportOracle.setSecondReporter, (next));
        _schedule(timelock24, address(oracle), reporterCall);
        _schedule(timelock24, address(vault), operatorCall);
        vm.warp(block.timestamp + 24 hours);
        _execute(timelock24, address(oracle), reporterCall);
        vm.expectRevert(IReportOracle.SameReporter.selector);
        _execute(timelock24, address(vault), operatorCall);
        assertFalse(vault.isOperator(next));
        assertEq(oracle.secondReporter(), next);
    }
}
