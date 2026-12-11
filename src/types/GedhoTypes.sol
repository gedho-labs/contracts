// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice What the vault allows right now.
/// @dev The order of strength is WindDown, Emergency, Held, then NoShort or Normal.
enum Status {
    Normal,
    Held,
    Emergency,
    NoShort,
    WindDown
}

/// @notice Why the vault is held. Several reasons can be active together.
library HoldReason {
    /// @dev No valid hourly report in time. Ends when the last reported hour is recent again.
    uint256 internal constant REPORT_LATE = 1 << 0;
    /// @dev The two reports of the same time differ. Ends when they match.
    uint256 internal constant REPORT_MISMATCH = 1 << 1;
    /// @dev Matching reports broke a limit. Ends when accepted as exceptional, or replaced.
    uint256 internal constant REPORT_LIMIT = 1 << 2;
    /// @dev Asset and short differ too much. Judged by reports, finished commands, final rounds and public
    /// sales.
    uint256 internal constant POSITION = 1 << 3;
    /// @dev guard() was used. Ends when reports settle its order.
    uint256 internal constant GUARD = 1 << 4;
    /// @dev emergencyExit() was used. Ends when reports settle its order.
    uint256 internal constant EMERGENCY_EXIT = 1 << 5;
    /// @dev The asset price is old or disagrees with the pool. Ends when the price is good again.
    uint256 internal constant PRICE = 1 << 6;
}

/// @notice One set of books: the vault, or the part of a round that is leaving or entering.
/// @dev USDG has 6 decimals, the asset and the short those of the token. Money at Lighter that belongs
/// to the book is collateral + shortNotional + adjustment + boxReceivable.
struct Book {
    /// @dev Asset held by the contract for this book. Counted, not read from the balance.
    uint256 asset;
    /// @dev Deposits to Lighter minus withdrawals from it, without funding.
    int256 collateral;
    /// @dev Asset sold short. A multiple of the lot of the market.
    uint256 shortSize;
    /// @dev USDG the open short was sold for.
    int256 shortNotional;
    /// @dev Losses that are in no other field. Never positive.
    int256 adjustment;
    /// @dev USDG of the capital that waits in the vault.
    uint256 capitalCash;
    /// @dev USDG of the Funding Box in the vault.
    uint256 boxCash;
    /// @dev USDG of the Funding Box still at Lighter. Negative when the box owes Lighter.
    /// boxCash + boxReceivable is never negative.
    int256 boxReceivable;
    /// @dev Asset that a protection must still sell from this book.
    uint256 assetToSell;
}

enum CommandKind {
    Entry,
    Exit,
    Adjust,
    Align,
    Reset,
    Reopen,
    Guard,
    EmergencyExit,
    AdminClose,
    WindDown
}

/// @notice Permission to change the short and trade the asset by a limited amount.
struct Command {
    CommandKind kind;
    /// @dev True when the short grows.
    bool opensShort;
    /// @dev True when the order was sent by the contract, so it has no deadline.
    bool sentByContract;
    /// @dev Reports said that nothing more will be filled.
    bool reported;
    /// @dev The books are final.
    bool finished;
    uint64 issuedAt;
    /// @dev Last moment at which a fill counts. Zero without a deadline.
    uint64 deadline;
    uint256 size;
    uint256 filledSize;
    uint256 filledNotional;
    /// @dev Amount of the asset the command may trade, and the result so far.
    bool sellsAsset;
    uint256 assetLimit;
    uint256 assetTraded;
    uint256 usdgTraded;
    /// @dev Cost against the Chainlink price of the part that belongs to the vault, short and asset
    /// together. Negative is a gain. Only a positive total is charged.
    int256 cost;
}

enum ReportKind {
    Hourly,
    Execution
}

/// @notice Total fills of one command since it was issued. A report holds every command that was
/// issued at or before its time and not yet reported as done, once, operator commands first, then
/// those sent by the contract, each in the order of their id. Operator commands without an order are
/// left out.
struct Fill {
    uint256 commandId;
    uint256 size;
    uint256 notional;
    /// @dev Chainlink round that was in force while the command was open. Only read when the size
    /// grew since the report before.
    uint80 priceRoundId;
    /// @dev Nothing more will be filled.
    bool done;
}

/// @notice All Lighter accounts of the vault together, at one moment.
struct Report {
    ReportKind kind;
    /// @dev Rises by one with every accepted report.
    uint64 number;
    /// @dev Moment described. An hourly report is exactly on the hour, an execution report never.
    uint64 time;
    /// @dev Funding of the hour that ended at `time`. Positive is received. Zero in an execution
    /// report.
    int256 funding;
    uint256 shortSize;
    /// @dev Account value plus shortSize times the price Lighter used for it. Holds no asset price.
    int256 cash;
    /// @dev Everything credited from outside since the start, also what others sent.
    uint256 depositsCredited;
    /// @dev Withdrawals to the vault that Lighter executed since the start.
    uint256 withdrawalsExecuted;
    /// @dev Lighter reduced the short by itself, by liquidation or auto-deleveraging.
    bool liquidated;
    uint256 liquidatedSize;
    uint256 liquidatedNotional;
    /// @dev Chainlink round in force since the report before. Only read with `liquidated`.
    uint80 liquidationRoundId;
    Fill[] fills;
}

enum RoundPhase {
    None,
    Executing,
    Finalized,
    Aborted
}

/// @notice Requests of one kind, entries or exits, that go into a round together.
struct Batch {
    /// @dev Hour of the first request.
    uint64 hour;
    /// @dev Batch that took this one over while it waited, zero when none did.
    uint256 parent;
    /// @dev Round that took the batch, zero while it waits.
    uint64 roundHour;
    uint256 usdg;
    uint256 asset;
    /// @dev Sum of the values of its entries.
    uint256 value;
    uint256 shares;
}

/// @notice One hourly round. A request gets its part of the totals.
struct Round {
    RoundPhase phase;
    uint64 hour;
    /// @dev Batches that the round took, zero for a kind it did not take.
    uint256 entryBatch;
    uint256 exitBatch;
    uint256 entryCommandId;
    uint256 exitCommandId;
    uint256 entryUsdg;
    uint256 entryAsset;
    /// @dev Price for the asset, 8 decimals, the lower of Chainlink and pool.
    uint256 entryPrice;
    /// @dev Chainlink price when the round closed, 8 decimals.
    uint256 assetPrice;
    /// @dev Denominator of entry parts. Not below the sum of all requests.
    uint256 entryValue;
    /// @dev USD per share when the round closed, 18 decimals.
    uint256 sharePrice;
    uint256 sharesMinted;
    uint256 refundUsdg;
    uint256 refundUsdgFunded;
    uint256 refundAsset;
    uint256 exitShares;
    /// @dev Shares that were not closed, and the batch they went to.
    uint256 exitSharesReturned;
    uint256 carryBatch;
    uint256 exitUsdg;
    uint256 exitUsdgFunded;
}

/// @notice What the owner of an entry receives after its round.
enum EntryPayout {
    Shares,
    /// @dev The shares are split into Fix and Yield.
    FixAndYield,
    /// @dev The shares are split and the Yield is sold. Fix and Yield when the sale gives too little.
    FixAndUsdg
}

/// @notice Chosen with the deposit, and never changed.
struct EntryChoice {
    EntryPayout payout;
    /// @dev Series to split into. Shares when it no longer runs.
    uint256 seriesId;
    /// @dev Least USDG for 1e18 Yield.
    uint256 minYieldPrice;
}

struct EntryRequest {
    address owner;
    uint256 batch;
    uint256 usdg;
    uint256 asset;
    /// @dev USDG value when it was requested. Counts until the round is final.
    uint256 value;
    bool cancelled;
    bool sharesPaid;
    bool assetPaid;
    uint256 usdgPaid;
    EntryChoice choice;
}

struct ExitRequest {
    address owner;
    uint256 batch;
    uint256 shares;
    uint256 usdgPaid;
    bool cancelled;
    /// @dev Request for the shares that the round could not close, zero while there is none.
    uint256 next;
}

enum WithdrawalPurpose {
    SeriesPayment,
    ExitPayout,
    EntryRefund,
    FundingSweep,
    Capital,
    /// @dev Protocol fee at Lighter. Filled after every other ticket.
    FeeWithdrawal,
    /// @dev Asked without a ticket.
    NoTicket
}

/// @notice Money asked from Lighter. Arrivals fill series payments first, then exit payouts and entry
/// refunds, then funding sweeps and capital, then the protocol fee, each in order of their number.
struct WithdrawalTicket {
    WithdrawalPurpose purpose;
    /// @dev Series id or round hour.
    uint256 ref;
    uint256 amount;
    uint256 received;
}

struct Series {
    address fix;
    address yield;
    uint64 openedAt;
    uint64 maturity;
    /// @dev USD per share, 18 decimals.
    uint256 sharePriceAtOpen;
    int256 indexAtOpen;
    /// @dev Shares in one pack, 18 decimals. One pack is worth 1 USD when the series opens.
    uint256 sharesPerPack;
    uint256 packs;
    uint256 lockedShares;
    bool settled;
    /// @dev Packs at settlement. Later redemptions do not change it.
    uint256 packsAtSettlement;
    /// @dev USDG for all Yield, and the part that arrived.
    uint256 yieldUsdg;
    uint256 yieldUsdgFunded;
    /// @dev Shares for all Fix.
    uint256 fixShares;
    /// @dev Wind-down: what Yield gets first from one pack, USD with 18 decimals.
    uint256 yieldLimit;
    uint256 fixRedeemed;
    uint256 yieldRedeemed;
    /// @dev Wind-down: packs whose shares were exchanged.
    uint256 packsExchanged;
    /// @dev Protocol fee of GedhoControl when the series opened, 1e18 is 100%. Charged at settlement. Last,
    /// so that the series of an upgraded proxy keep their fields.
    uint256 feeRate;
}
