// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";

/// @notice Chainlink feed that keeps every round. A round id is the phase and a number inside it.
/// @dev An unknown round of a known phase is empty, one of an unknown phase fails, as on chain.
contract MockOracle is IAggregatorV3 {
    struct Round {
        int256 answer;
        uint256 updatedAt;
    }

    uint8 public constant decimals = 8;
    string public constant description = "ETH / USD";

    uint16 public phaseId = 1;
    bool public broken;
    mapping(uint16 phase => Round[]) private _rounds;

    constructor(int256 answer) {
        push(answer);
    }

    /// @notice New round now.
    function push(int256 answer) public {
        pushAt(answer, block.timestamp);
    }

    function pushAt(int256 answer, uint256 updatedAt) public {
        _rounds[phaseId].push(Round(answer, updatedAt));
    }

    /// @notice New phase. Its rounds start at 1 again.
    function startPhase(int256 answer) external {
        ++phaseId;
        push(answer);
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "broken");
        return _get(phaseId, _rounds[phaseId].length);
    }

    function getRoundData(uint80 roundId)
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        require(!broken, "broken");
        uint16 phase = uint16(roundId >> 64);
        require(phase != 0 && phase <= phaseId, "no such phase");
        return _get(phase, uint64(roundId));
    }

    function _get(uint16 phase, uint256 number)
        private
        view
        returns (uint80 id, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredIn)
    {
        id = uint80(phase) << 64;
        if (number != 0 && number <= _rounds[phase].length) {
            Round storage round = _rounds[phase][number - 1];
            id |= uint80(number);
            (answer, startedAt, updatedAt) = (round.answer, round.updatedAt, round.updatedAt);
        }
        answeredIn = id;
    }
}
