// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoControl} from "../interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {Batch, EntryRequest, ExitRequest, Round} from "./GedhoTypes.sol";

/// @notice Contracts the queue works with. They change only with an upgrade.
struct QueueAddresses {
    IGedhoMarket market;
    IGedhoControl control;
    IGedhoVault vault;
    IGedhoSeries series;
    IReportOracle oracle;
    IZkLighter lighter;
    /// @dev SwapRouter02 of Uniswap v3, and the factory of its pools.
    address swapRouter;
    address poolFactory;
}

/// @notice The new batch of one kind, and the batch that waits for a round. Zero when there is none.
struct LiveBatches {
    uint256 fresh;
    uint256 waiting;
}

/// @notice Everything the queue stores.
struct QueueState {
    /// @dev Number of requests, entries and exits together. The first one is 1.
    uint256 requests;
    mapping(uint256 requestId => EntryRequest) entries;
    mapping(uint256 requestId => ExitRequest) exits;
    /// @dev Number of batches. The first one is 1.
    uint256 batches;
    mapping(uint256 batchId => Batch) batch;
    LiveBatches entryBatches;
    LiveBatches exitBatches;
    mapping(uint64 hour => Round) round;
    uint64 openRound;
    /// @dev Values of entries that are not final yet.
    uint256 waitingValue;
}
