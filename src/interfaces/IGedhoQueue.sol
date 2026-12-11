// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {
    Batch,
    EntryChoice,
    EntryPayout,
    EntryRequest,
    ExitRequest,
    Round,
    Status
} from "../types/GedhoTypes.sol";
import {IGedhoUpgradeable} from "./IGedhoControl.sol";

/// @notice Requests to enter and leave, the hourly round, and the claims.
/// @dev Entries and exits have their own batches. Requests of this hour share the new batch. Older
/// requests that no round took are one waiting batch, which the next round takes as a whole.
interface IGedhoQueue is IGedhoUpgradeable {
    /// @notice Marks the proxy as initialized, once. The queue has nothing else to set.
    /// @custom:caller deployer
    function initialize() external;

    event EntryRequested(
        uint256 indexed requestId,
        address indexed owner,
        uint256 indexed batch,
        uint256 usdg,
        uint256 asset,
        EntryChoice choice
    );
    event EntryCancelled(uint256 indexed requestId, address indexed owner);
    event EntryClaimed(
        uint256 indexed requestId,
        address indexed owner,
        uint256 shares,
        uint256 refundUsdg,
        uint256 refundAsset
    );
    /// @notice The choice of the owner was carried out. `payout` is what the owner received: the choice,
    /// Fix and Yield when the Yield sold for too little, or FV when the series no longer splits.
    event EntryFulfilled(
        uint256 indexed requestId,
        address indexed owner,
        EntryPayout payout,
        uint256 shares,
        uint256 packs,
        uint256 usdg
    );
    event ExitRequested(
        uint256 indexed requestId, address indexed owner, uint256 indexed batch, uint256 shares
    );
    event ExitCancelled(uint256 indexed requestId, address indexed owner, uint256 shares);
    event ExitClaimed(uint256 indexed requestId, address indexed owner, uint256 usdg);
    /// @notice The shares that a round could not close are now a request of their own.
    event ExitCarried(uint256 indexed requestId, uint256 indexed nextRequestId, uint256 shares);
    event BatchMerged(uint256 indexed batch, uint256 indexed parent);
    event BatchTaken(uint256 indexed batch, uint64 indexed roundHour);
    event RoundClosed(
        uint64 indexed hour,
        uint256 entryUsdg,
        uint256 entryAsset,
        uint256 entryPrice,
        uint256 entryValue,
        uint256 exitShares,
        uint256 sharePrice,
        uint256 assetPrice
    );
    event RoundFinalized(
        uint64 indexed hour,
        uint256 sharesMinted,
        uint256 refundUsdg,
        uint256 refundAsset,
        uint256 exitSharesReturned,
        uint256 carryBatch,
        uint256 exitUsdg
    );
    event RoundAborted(
        uint64 indexed hour,
        uint256 sharesMinted,
        uint256 refundUsdg,
        uint256 refundAsset,
        uint256 exitSharesReturned
    );
    event RoundFunded(uint64 indexed hour, uint256 exitUsdg, uint256 refundUsdg);

    /// @notice The caller does not own the request.
    error NotOwner(uint256 requestId);
    /// @notice The request does not exist, was cancelled, or was fully paid.
    error RequestClosed(uint256 requestId);
    /// @notice A round already took the request.
    error RequestTaken(uint256 requestId);
    /// @notice The round cannot close now, or nothing can be taken.
    error RoundNotReady(uint64 hour);
    /// @notice An earlier round must be finalized first.
    error RoundExecuting(uint64 hour);
    /// @notice No round is executing.
    error NoOpenRound();
    /// @notice There is nothing to pay yet.
    error NothingToClaim(uint256 requestId);
    /// @notice The status does not allow this.
    error StatusForbids(Status status);
    /// @notice The deposit is below the minimum.
    error BelowMinimum(uint256 value, uint256 minimum);
    /// @notice The vault would grow larger than one order at Lighter can close.
    error VaultFull(uint256 room);
    /// @notice Nothing was sent.
    error ZeroAmount();
    /// @notice A request needs an owner.
    error NoOwner();
    /// @notice Lighter stopped for good.
    error LighterStopped();
    /// @notice Only the vault can call this.
    error NotVault();
    /// @notice The owner chose FV, which claimEntry pays.
    error NoChoice(uint256 requestId);
    /// @notice Fix + USDG needs a least price for the Yield.
    error BadChoice();
    /// @notice Too little gas for the sale of the Yield. Call again with more.
    error GasTooLow();
    /// @notice The router does not swap in the pools of the factory.
    error WrongRouter();

    /// @notice Sends USDG, the asset, or both. The money counts only after the round is final.
    /// @param choice What the owner receives after the round.
    /// @custom:caller anyone
    function requestEntry(uint256 usdg, uint256 asset, address owner, EntryChoice calldata choice)
        external
        returns (uint256 requestId);

    /// @notice Returns a deposit that no round took.
    /// @dev Owner only. Not stopped by any status.
    /// @custom:caller owner
    function cancelEntry(uint256 requestId) external;

    /// @notice Locks FV that will leave.
    /// @custom:caller anyone
    function requestExit(uint256 shares, address owner) external returns (uint256 requestId);

    /// @notice Returns FV that no round took.
    /// @dev Owner only. Not stopped by any status.
    /// @custom:caller owner
    function cancelExit(uint256 requestId) external;

    /// @notice Closes the round of this hour: sets prices and issues the orders.
    /// @custom:caller anyone
    function closeRound() external;

    /// @notice Finalizes the open round after its reports and asset trades.
    /// @custom:caller anyone
    function finalizeRound() external;

    /// @notice Pays FV, the asset and the USDG that arrived so far to the owner of the request. Call it
    /// again when more USDG arrived. Anyone can call it, but when the owner chose more than FV, only
    /// the owner takes the FV this way.
    /// @dev Not stopped by any status.
    /// @custom:caller anyone
    function claimEntry(uint256 requestId)
        external
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset);

    /// @notice Carries out the choice of the owner once its round is final: splits the FV of the
    /// request into Fix and Yield of the chosen series, and sells the Yield in its pool when asked. The
    /// owner receives Fix and Yield when the sale gives less than the least price or the pool is
    /// missing, and FV when the series no longer splits. Leftover FV below one pack goes to the owner.
    /// @dev Not for USDG and the asset that come back; claimEntry pays those.
    /// @custom:caller anyone
    function fulfillEntry(uint256 requestId)
        external
        returns (EntryPayout payout, uint256 shares, uint256 packs, uint256 usdg);

    /// @notice Pays the USDG that arrived so far to the owner of the request. Call it again when more
    /// arrived. Anyone can call it.
    /// @dev Not stopped by any status.
    /// @custom:caller anyone
    function claimExit(uint256 requestId) external returns (uint256 usdg);

    /// @notice Makes a request for the shares that the round of `requestId` could not close. They are
    /// already waiting for the next round without it. Anyone can call it, once.
    /// @custom:caller anyone
    function carryExit(uint256 requestId) external returns (uint256 nextRequestId);

    /// @notice Counts USDG that arrived for a round.
    /// @dev Vault only.
    /// @custom:caller vault
    function fundRound(uint64 hour, uint256 exitUsdg, uint256 refundUsdg) external;

    /// @notice Ends the open round when the vault winds down.
    /// @dev Vault only.
    /// @custom:caller vault
    function abortRound(
        uint256 sharesMinted,
        uint256 refundUsdg,
        uint256 refundAsset,
        uint256 exitSharesReturned
    ) external;

    /// @custom:caller view
    function entryRequest(uint256 requestId) external view returns (EntryRequest memory);

    /// @custom:caller view
    function exitRequest(uint256 requestId) external view returns (ExitRequest memory);

    /// @custom:caller view
    function batch(uint256 batchId) external view returns (Batch memory);

    /// @notice Batches of new requests, and the batches that wait for a round.
    /// @custom:caller view
    function liveBatches()
        external
        view
        returns (uint256 newEntry, uint256 waitingEntry, uint256 newExit, uint256 waitingExit);

    /// @custom:caller view
    function round(uint64 hour) external view returns (Round memory);

    /// @notice Hour of the round that is executing, zero when there is none.
    /// @custom:caller view
    function openRound() external view returns (uint64);

    /// @custom:caller view
    function previewEntry(uint256 requestId)
        external
        view
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset, uint256 usdgWaiting);

    /// @return usdg What claimExit() pays now.
    /// @return usdgWaiting USDG of the request that has not arrived.
    /// @return sharesWaiting FV that waits for a round: all of it until the round is final, then the part
    /// that came back until carryExit() makes it a request.
    /// @custom:caller view
    function previewExit(uint256 requestId)
        external
        view
        returns (uint256 usdg, uint256 usdgWaiting, uint256 sharesWaiting);
}
