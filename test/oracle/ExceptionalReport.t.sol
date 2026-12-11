// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoAccess} from "../../src/interfaces/IGedhoControl.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {Report, ReportKind} from "../../src/types/GedhoTypes.sol";
import {OracleSetup} from "./OracleSetup.sol";

/// @notice A report beyond the limits counts after Admin approved exactly what both reporters sent and
/// a day passed. Admin gives no numbers.
contract ExceptionalReportTest is OracleSetup {
    uint64 internal constant NEXT = HOUR + 1 hours;

    /// @dev Matching reports with less short and cash than the books.
    function _heldReport() internal returns (Report memory r) {
        vm.warp(NEXT + 1 minutes);
        r = _hourly(NEXT);
        r.shortSize -= r.shortSize / 100 / lot * lot;
        r.cash -= 100e6;
        _expectHeld(r, 1 << 3 | 1 << 6);
    }

    function test_exceptionalAfterADay() public {
        Report memory r = _heldReport();
        bytes32 reportHash = keccak256(abi.encode(r));
        vm.prank(admin);
        oracle.approveExceptional(reportHash, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IReportOracle.ExceptionalNotReady.selector, vm.getBlockTimestamp() + 1 days
            )
        );
        oracle.executeExceptional(r);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setPrice(START_PRICE);
        vm.prank(stranger);
        oracle.executeExceptional(r);

        assertEq(oracle.lastNumber(), 1);
        assertEq(vault.book().shortSize, r.shortSize);
        Report memory next = _report(ReportKind.Execution, uint64(vm.getBlockTimestamp()));
        assertEq(next.cash, r.cash, "the books expect what the report showed");
    }

    /// @dev Admin only starts the time for numbers both reporters sent, and cannot change them.
    function test_adminGivesNoNumbers() public {
        Report memory r = _heldReport();
        Report memory own = abi.decode(abi.encode(r), (Report));
        own.cash += 100e6;
        bytes32 ownHash = keccak256(abi.encode(own));
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.NotHeld.selector, ownHash));
        oracle.approveExceptional(ownHash, 0);
        vm.expectRevert(IReportOracle.NotReporter.selector);
        oracle.submit(own);
        oracle.approveExceptional(keccak256(abi.encode(r)), 0);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.NotHeld.selector, ownHash));
        oracle.executeExceptional(own);

        vm.prank(stranger);
        vm.expectRevert(IGedhoAccess.NotAdmin.selector);
        oracle.approveExceptional(keccak256(abi.encode(r)), 0);
    }

    function test_newReportWithdrawsTheApproval() public {
        Report memory r = _heldReport();
        bytes32 reportHash = keccak256(abi.encode(r));
        vm.prank(admin);
        oracle.approveExceptional(reportHash, 0);
        _submit(reporter, r);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.NotHeld.selector, reportHash));
        oracle.executeExceptional(r);
    }

    /// @dev The approval lifts the day and month limits for at most 7 days after the day.
    function test_fundingAllowance() public {
        Report memory r = _heldReport();
        bytes32 reportHash = keccak256(abi.encode(r));
        uint64 longest = uint64(vm.getBlockTimestamp() + 1 days + 7 days);
        vm.startPrank(admin);
        vm.expectRevert(abi.encodeWithSelector(IReportOracle.AllowanceTooLong.selector, longest));
        oracle.approveExceptional(reportHash, longest + 1);
        oracle.approveExceptional(reportHash, longest);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setPrice(START_PRICE);
        oracle.executeExceptional(r);
        assertEq(oracle.fundingAllowanceUntil(), longest);
    }
}
