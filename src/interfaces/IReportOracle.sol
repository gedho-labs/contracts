// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Report} from "../types/GedhoTypes.sol";
import {IGedhoUpgradeable} from "./IGedhoControl.sol";

/// @notice Receives two reports of the same moment, compares them, checks the limits and passes one
/// report to the vault. Slot 0 is any active operator of the vault, slot 1 is the second reporter.
interface IReportOracle is IGedhoUpgradeable {
    event ReportSubmitted(
        uint8 indexed slot, address indexed reporter, uint64 indexed number, Report report
    );
    event ReportMismatch(uint64 indexed number);
    event ReportHeld(uint64 indexed number, bytes32 reportHash, uint256 limits);
    event ReportAccepted(uint64 indexed number, uint64 indexed time, bytes32 reportHash);
    event ExceptionalReportApproved(
        uint64 indexed number, bytes32 indexed reportHash, uint64 readyAt, uint64 fundingUntil
    );
    event ExceptionalReportWithdrawn(uint64 indexed number, bytes32 indexed reportHash);
    event SecondReporterChanged(address indexed oldReporter, address indexed newReporter);

    /// @notice The caller is neither an operator nor the second reporter.
    error NotReporter();
    /// @notice One address cannot fill both slots.
    error SameReporter();
    /// @notice The report is not the next one.
    error WrongNumber(uint64 expected);
    /// @notice The time is in the future, not later than the last report, or skips an hour.
    error WrongTime(uint64 expected);
    /// @notice An execution report carries funding or is exactly on the hour.
    error FundingOutsideHour();
    /// @notice A command is missing, unknown, twice or in the wrong place, its fill is below an earlier
    /// report, or it is done too early.
    error BadFill(uint256 commandId);
    /// @notice The Chainlink round was not in force while the command was open, or, for a liquidation,
    /// since the report before.
    error BadPriceRound(uint80 roundId);
    /// @notice No held report has this hash.
    error NotHeld(bytes32 reportHash);
    /// @notice The allowance is too long.
    error AllowanceTooLong(uint64 limit);
    /// @notice The waiting time of the exceptional report is not over.
    error ExceptionalNotReady(uint64 readyAt);

    /// @notice Sends or replaces the report of the caller. The second matching report within the
    /// limits is applied in the same transaction.
    /// @dev Reporter only. Not stopped by any status except WindDown.
    /// @custom:caller reporter
    function submit(Report calldata report) external;

    /// @notice Starts the 24 hours for a held report. Both reporters must have sent it exactly the
    /// same. A new report from either of them cancels the approval.
    /// @dev Admin only. Admin cannot give numbers.
    /// @param fundingUntil After the report is accepted, reports up to this time are not held for the
    /// day and month limits. At most 7 days after the 24 hours. Zero lifts nothing.
    /// @custom:caller admin
    function approveExceptional(bytes32 reportHash, uint64 fundingUntil) external;

    /// @notice Applies an approved report after the waiting time, makes the books equal to it, and
    /// starts the funding windows again. Anyone can call it.
    /// @custom:caller anyone
    function executeExceptional(Report calldata report) external;

    /// @notice Sets the second reporter once, through the proxy.
    /// @custom:caller deployer
    function initialize(address secondReporter) external;

    /// @notice Replaces the second reporter.
    /// @dev 24 hour timelock only.
    /// @custom:caller timelock-24h
    function setSecondReporter(address reporter) external;

    /// @custom:caller view
    function secondReporter() external view returns (address);

    /// @notice Reports up to this time are not held for the day and month limits.
    /// @custom:caller view
    function fundingAllowanceUntil() external view returns (uint64);

    /// @notice Report waiting in a slot for the next number.
    /// @custom:caller view
    function submitted(uint8 slot) external view returns (Report memory);

    /// @custom:caller view
    function lastNumber() external view returns (uint64);

    /// @notice Time of the last accepted report of any kind.
    /// @custom:caller view
    function lastTime() external view returns (uint64);

    /// @notice Time of the last accepted hourly report.
    /// @custom:caller view
    function lastHour() external view returns (uint64);

    /// @notice Funding rate of the last 24 and 720 hours, scaled by 1e18.
    /// @custom:caller view
    function fundingWindows() external view returns (int256 day, int256 month);

    /// @notice Limits a report breaks, one bit for each, zero when it is within all of them.
    /// @dev Bit 0 hour, 1 day, 2 month, 3 short size, 4 fill price, 5 fill size, 6 cash,
    /// 7 liquidation that the books do not explain.
    /// @custom:caller view
    function limitsBroken(Report calldata report) external view returns (uint256);
}
