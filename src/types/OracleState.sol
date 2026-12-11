// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice Starts the waiting time of one report that both reporters sent.
struct Approval {
    bytes32 reportHash;
    uint64 readyAt;
    uint64 fundingUntil;
}

/// @notice Everything the report oracle stores.
struct OracleState {
    address secondReporter;
    uint64 lastNumber;
    uint64 lastTime;
    uint64 lastHour;
    uint64 fundingAllowanceUntil;
    /// @dev Hour before which the funding windows see nothing.
    uint64 windowStart;
    /// @dev Sum of the funding rates up to each hour, 1e18 is 100%, by hour in a ring.
    mapping(uint256 slot => int256) sums;
    /// @dev Encoded report of each slot and who sent it.
    bytes[2] slots;
    address[2] senders;
    Approval approval;
}
