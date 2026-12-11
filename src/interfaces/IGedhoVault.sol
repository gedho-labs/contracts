// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";

import {
    Book,
    Command,
    CommandKind,
    Report,
    Status,
    WithdrawalPurpose,
    WithdrawalTicket
} from "../types/GedhoTypes.sol";
import {IGedhoUpgradeable} from "./IGedhoControl.sol";
import {IGedhoMarket} from "./IGedhoMarket.sol";

/// @notice Events of the vault. Every contract of its code emits them from its address.
interface IVaultEvents {
    event StatusChanged(Status indexed status, Status indexed baseStatus, uint256 holdReasons);
    /// @notice The books of the vault after a change. `assetPrice` is zero without a good price.
    event BookUpdated(Book book, int256 fundingIndex, uint256 supply, uint256 assetPrice);
    event FundingApplied(uint64 indexed hour, int256 funding, int256 vaultFunding, int256 index);
    event CostCharged(uint256 indexed commandId, uint256 cost, uint256 fromBox);
    event Liquidated(uint64 indexed time, uint256 size, uint256 notional, uint256 loss);
    /// @notice The values of an accepted report.
    event ReportApplied(
        uint64 indexed number,
        uint64 indexed time,
        uint256 shortSize,
        int256 cash,
        uint256 depositsCredited,
        uint256 withdrawalsExecuted
    );
    /// @notice An exceptional report made the books equal to itself.
    event BookReconciled(uint64 indexed number, int256 shortDelta, int256 cashDelta);
    /// @notice The books of the open round after a change.
    event RoundBooksUpdated(Book entry, Book leaving);

    event CommandIssued(
        uint256 indexed commandId,
        CommandKind indexed kind,
        bool opensShort,
        uint256 size,
        bool sellsAsset,
        uint256 assetLimit,
        uint64 deadline
    );
    event CommandFilled(uint256 indexed commandId, uint256 size, uint256 notional, bool done);
    event CommandFinished(uint256 indexed commandId);
    /// @notice A protection ended the command early.
    event CommandCut(uint256 indexed commandId, uint64 deadline);
    /// @notice Trade of the asset. `commandId` is zero in a wind-down and after a lost short.
    event Swapped(
        uint256 indexed commandId, bool soldAsset, uint256 asset, uint256 usdg, uint256 assetPrice
    );

    event EntryStarted(uint64 indexed roundHour, uint256 usdg, uint256 asset, uint256 value);
    event EntryFinished(
        uint64 indexed roundHour, uint256 shares, uint256 refundUsdg, uint256 refundAsset
    );
    event ExitStarted(uint64 indexed roundHour, uint256 shares);
    event ExitFinished(uint64 indexed roundHour, uint256 sharesBurned, uint256 usdg);
    event SeriesPaid(uint256 indexed seriesId, uint256 usdg, uint256 sharesBurned);
    /// @notice The protocol fee of a series at its settlement. `fromCash` was in the vault, the rest is
    /// at Lighter. Not emitted without a fee.
    event FeeCharged(uint256 indexed seriesId, uint256 fee, uint256 fromCash, int256 fundingIndex);
    event FeeSent(address indexed treasury, uint256 amount);

    event CollateralDeposited(uint256 amount, uint256 totalSent);
    event WithdrawalRequested(
        uint256 indexed ticketId, WithdrawalPurpose indexed purpose, uint256 ref, uint256 amount
    );
    /// @notice Lighter refused the request. The ticket stays open.
    event WithdrawalRefused(uint256 indexed ticketId, uint256 amount);
    event WithdrawalReceived(uint256 amount, uint256 totalReceived);
    event TicketFilled(uint256 indexed ticketId, uint256 amount, bool complete);
    /// @notice Part of a funding ticket now pays a series.
    event TicketConverted(uint256 indexed fromTicket, uint256 indexed toTicket, uint256 amount);

    event OperatorAdded(address indexed operator, uint8 indexed apiKeySlot, bytes publicKey);
    event OperatorRevoked(address indexed operator, uint8 indexed apiKeySlot);
    /// @notice Lighter took the command to remove a key, or refused it.
    event KeyRemovalSent(uint8 indexed apiKeySlot, bool accepted);
    event CodecChanged(address indexed oldCodec, address indexed newCodec, address target);

    event WindDownStarted(bool lighterStopped, uint256 supply);
    event WindDownReceived(
        uint256 usdg, uint256 asset, uint256 usdgPerShare, uint256 assetPerShare
    );
    event WindDownClaimed(address indexed owner, uint256 shares, uint256 usdg, uint256 asset);
}

/// @notice Errors of the vault.
interface IVaultErrors {
    /// @notice The caller is not an active operator.
    error NotOperator();
    /// @notice Only the queue can call this.
    error NotQueue();
    /// @notice Only the series contract can call this.
    error NotSeries();
    /// @notice Only the report oracle can call this.
    error NotOracle();
    /// @notice The status does not allow this.
    error StatusForbids(Status status);
    /// @notice The last hourly report is not of the current hour.
    error ReportNotFresh(uint64 lastHour);
    /// @notice Chainlink gave no price, or an old one.
    error PriceStale(uint256 updatedAt);
    /// @notice Chainlink and the pool differ too much.
    error PriceDeviates(uint256 chainlink, uint256 pool);
    /// @notice The asset has not risen enough for this.
    error PriceBelowTrigger(uint256 price, uint256 trigger);
    /// @notice Reports arrive, and the round given was not in force 30 minutes ago or is too low.
    error RiseNotSustained(uint80 roundId);
    /// @notice The last valid report is too recent for this.
    error OperatorNotSilent(uint64 lastHour);
    /// @notice This protection was already used and is not settled yet.
    error AlreadyTriggered();
    /// @notice Another command must finish first.
    error CommandOpen(uint256 commandId);
    /// @notice The command does not exist, or is finished.
    error CommandUnknown(uint256 commandId);
    /// @notice Reports have not settled the command.
    error CommandNotReported(uint256 commandId);
    /// @notice The next hour is too close to start a command.
    error TooCloseToHour();
    /// @notice The trade is larger than the command allows.
    error AboveLimit(uint256 limit);
    /// @notice The asset trade of the command is not complete.
    error AssetTradeIncomplete(uint256 missing);
    /// @notice The result is below the minimum.
    error PriceTooLow(uint256 received, uint256 minimum);
    /// @notice A series is open or not fully paid.
    error SeriesActive();
    /// @notice The payment is larger than the Funding Box.
    error BoxTooSmall(int256 box);
    /// @notice Lighter stopped for good.
    error LighterStopped();
    /// @notice The API key slot cannot be used.
    error BadApiKeySlot(uint8 slot);
    /// @notice The account is the main account of the vault.
    error NotSubaccount(uint48 accountIndex);
    /// @notice A round is executing.
    error RoundOpen(uint64 hour);
    /// @notice Money that the command needs has not arrived from Lighter.
    error CapitalMissing(uint256 missing);
    /// @notice There is nothing to do.
    error NothingToDo();
    /// @notice A command built by the codec changed a balance, or has a forbidden target.
    error CodecMisbehaved();
    /// @notice The codec builds orders of another market.
    error WrongMarket(address market);
    /// @notice The address or slot is already used.
    error OperatorExists();
    /// @notice The wind-down conditions are not met.
    error WindDownNotAllowed();
    /// @notice The asset of the wind-down is shared now, not sold.
    error AssetShared();
    /// @notice The seed was already deposited.
    error AlreadySeeded();
    /// @notice This code only runs at the address of its vault.
    error NotVault();
    /// @notice A contract of its code is of another vault, or was built with other values.
    error WrongExtension(address extension);
    /// @notice The router and the factory would trade in another pool than the one of the market.
    error WrongPool(address pool);
}

/// @notice Functions of the contract that holds the money and the data: those that other contracts of
/// Gedho call, what they read, and the FV token.
interface IVaultMain is
    IERC20Metadata,
    IERC20Permit,
    IGedhoUpgradeable,
    IVaultEvents,
    IVaultErrors
{
    /// @notice Names the FV token and sets the codec, once, through the proxy. Fails unless the extension
    /// and the code of the wind-down were built for this address and with the same values.
    /// @custom:caller deployer
    function initialize(address codec) external;

    // ---------------------------------------------------------------- rounds, queue only

    /// @notice Takes the entries of a round and issues the order for their short. Never fails because
    /// of their size or of the books.
    /// @return commandId Zero when entries cannot be taken now. Nothing is taken then.
    /// @return value Denominator for the parts of the requests, USDG.
    /// @return price Price for the asset, the lower of Chainlink and pool.
    /// @custom:caller queue
    function beginEntry(uint64 roundHour, uint256 usdg, uint256 asset)
        external
        returns (uint256 commandId, uint256 value, uint256 price);

    /// @notice Mints shares for the part that became a position. The rest is the refund. Without a
    /// position, or when the vault has no short, everything is the refund.
    /// @custom:caller queue
    function finalizeEntry(uint64 roundHour)
        external
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset);

    /// @notice Sets the part of the leaving shares apart and issues the order for their short. Without
    /// a short the command has no size and only sells the asset.
    /// @return commandId Zero when the order would be smaller than one lot. Nothing is set
    /// apart then.
    /// @custom:caller queue
    function beginExit(uint64 roundHour, uint256 shares) external returns (uint256 commandId);

    /// @notice Pays the part that was closed. The rest joins the vault again for `sharesReturned`.
    /// @custom:caller queue
    function finalizeExit(uint64 roundHour) external returns (uint256 sharesReturned, uint256 usdg);

    // ---------------------------------------------------------------- series only

    /// @notice Charges the protocol fee of a series that ends, before its Yield is counted: `rate` of the
    /// rise of the index above the higher of `indexAtOpen` and the peak, for all shares. Lowers the index
    /// and the Funding Box by it. The peak becomes the index after the fee when that is higher.
    /// @return fundingIndex After the fee.
    /// @custom:caller series
    function chargeFee(uint256 seriesId, uint256 rate, int256 indexAtOpen)
        external
        returns (int256 fundingIndex);

    /// @notice Pays a series from the Funding Box and burns shares of the same value.
    /// @custom:caller series
    function settleSeries(uint256 seriesId, uint256 usdg) external returns (uint256 sharesBurned);

    // ---------------------------------------------------------------- oracle only

    /// @notice Applies a report that passed every check. An exceptional report also makes the books
    /// equal to itself.
    /// @custom:caller oracle
    function applyReport(Report calldata report, bool exceptional) external;

    /// @notice Sets or clears a hold that comes from the reports.
    /// @custom:caller oracle
    function setReportHold(uint256 reason, bool active) external;

    // ---------------------------------------------------------------- views

    /// @custom:caller view
    function market() external view returns (IGedhoMarket);

    /// @notice GedhoQueue, GedhoSeries and ReportOracle of this vault. GedhoMarkets checks a set with them.
    /// @custom:caller view
    function queue() external view returns (address);

    /// @custom:caller view
    function series() external view returns (address);

    /// @custom:caller view
    function oracle() external view returns (address);

    /// @notice Code of the functions that the vault does not have itself, except the wind-down.
    /// @custom:caller view
    function extension() external view returns (address);

    /// @notice Code of the wind-down.
    /// @custom:caller view
    function windDownCode() external view returns (address);

    /// @custom:caller view
    function status() external view returns (Status);

    /// @notice Active reasons of a hold, including the ones that come from time and price.
    /// @custom:caller view
    function holdReasons() external view returns (uint256);

    /// @custom:caller view
    function book() external view returns (Book memory);

    /// @notice Everything the shares own, in USDG.
    /// @custom:caller view
    function nav() external view returns (int256);

    /// @notice USD per share, 18 decimals, rounded down. Zero without shares, or when nothing is left for
    /// them.
    /// @custom:caller view
    function sharePrice() external view returns (uint256);

    /// @notice Funding since the start for one share, USD with 18 decimals.
    /// @custom:caller view
    function fundingIndex() external view returns (int256);

    /// @notice Checked asset price, 8 decimals. Fails when it cannot be trusted.
    /// @custom:caller view
    function assetPrice() external view returns (uint256);

    /// @notice What a report should show: the books after its fills and funding. Fails when Chainlink is
    /// older than `maxPriceAge`.
    /// @return shortSize All books together, before the liquidated size. Negative when the fills do not
    /// fit a book.
    /// @return cash Before the liquidated notional and any loss.
    /// @return notional Base of the tolerances, USDG: the larger short before and after the report, the
    /// liquidated size taken off.
    /// @custom:caller view
    function simulateReport(Report calldata report)
        external
        view
        returns (int256 shortSize, int256 cash, uint256 notional);

    /// @custom:caller view
    function command(uint256 commandId) external view returns (Command memory);

    /// @custom:caller view
    function openCommands() external view returns (uint256[] memory);

    /// @notice State without holds: Normal, NoShort, Emergency or WindDown.
    /// @custom:caller view
    function baseStatus() external view returns (Status);

    /// @notice A completely filled reset, or first opening at 2x, came after the last settlement, no
    /// command or round is open, and the asset is within 5% of the price at which the books are at 2x.
    /// False without a good price.
    /// @custom:caller view
    function readyForSeries() external view returns (bool);

    /// @notice When seed() was called, zero before.
    /// @custom:caller view
    function seededAt() external view returns (uint64);

    /// @custom:caller view
    function isOperator(address account) external view returns (bool);
}

/// @notice Functions that the vault runs with the code of its second contract, on its own data.
interface IVaultExtension is IVaultEvents, IVaultErrors {
    // ---------------------------------------------------------------- operator

    /// @notice Trades the asset for a command, within its limit and near the Chainlink price. For an entry
    /// or exit that is reported as done, anyone can trade what its fill needs and no more.
    /// @dev An operator can trade for any command. Anyone else only for an entry or exit that
    /// is reported as done.
    /// @custom:caller anyone
    function swapForCommand(uint256 commandId, uint256 amountIn, uint256 minOut)
        external
        returns (uint256 amountOut);

    /// @notice Shrinks the short back to 2x after the asset rose as far as the market allows.
    /// @custom:caller operator
    function startAdjustment() external returns (uint256 commandId);

    /// @notice Removes a difference between the asset and the short by reducing the larger one.
    /// @custom:caller operator
    function startAlign() external returns (uint256 commandId);

    /// @notice Moves the Funding Box into the capital, between two series, and asks Lighter for the
    /// money that startReset() needs to buy the asset.
    /// @return ticketId Zero when nothing is needed.
    /// @custom:caller operator
    function prepareReset() external returns (uint256 ticketId);

    /// @notice Brings the position to 2x after prepareReset(). Done at once when the difference is
    /// smaller than one lot.
    /// @custom:caller operator
    function startReset() external returns (uint256 commandId);

    /// @notice Opens the short at 2x when there is none: the first time, or after it was lost.
    /// @custom:caller operator
    function startReopen() external returns (uint256 commandId);

    // ---------------------------------------------------------------- anyone

    /// @notice Closes the books of a reported command and charges its cost. A command without an order
    /// counts as reported when its asset trade is complete, after its deadline, or for an operator.
    /// @custom:caller anyone
    function finishCommand(uint256 commandId) external;

    /// @notice Sends waiting capital to Lighter, and what the Funding Box owes Lighter. Money kept for a
    /// reset or for an open command that buys the asset stays. Less than Lighter takes waits for more.
    /// @custom:caller anyone
    function depositCollateral() external returns (uint256 amount);

    /// @notice Asks Lighter for the part of the Funding Box that was not asked for yet.
    /// @custom:caller anyone
    function sweepFunding() external returns (uint256 ticketId);

    /// @notice Asks again for withdrawals that Lighter did not execute, all of them or a part. Lighter
    /// ignores an amount above the free balance, so one call asks for at most half of what is missing.
    /// @custom:caller anyone
    function retryWithdrawal(uint256 amount) external;

    /// @notice Collects finished withdrawals and fills the tickets, some at a time when there are many.
    /// Series payments are also filled from the Funding Box and from capital in the vault that is not
    /// reserved, and without a short payouts and refunds from that capital. Withdrawals that nobody asked
    /// for become capital. In a wind-down it only fills tickets that pay others.
    /// @return amount Everything that was paid or booked: what arrived from Lighter, and what the vault paid
    /// from cash and capital it already had. Zero only when nothing happened.
    /// @custom:caller anyone
    function collect() external returns (uint256 amount);

    /// @notice Sends the protocol fee that is in the vault to the treasury of GedhoControl. Zero when
    /// there is none.
    /// @custom:caller anyone
    function sendFee() external returns (uint256 amount);

    /// @notice Asks for money from another Lighter account of the vault.
    /// @custom:caller anyone
    function recoverFromSubaccount(uint48 accountIndex, uint256 amount) external;

    /// @notice Shrinks the short and sells as much of the asset after a larger rise, when there were no
    /// reports for two hours, or when an adjustment was due half an hour ago and nothing was done.
    /// @param earlierRoundId Chainlink round in force 30 minutes ago. Only read when reports arrive.
    /// @custom:caller anyone
    function guard(uint80 earlierRoundId) external;

    /// @notice Closes the whole short and sells all of the asset after the largest rise, without reports
    /// for two hours.
    /// @custom:caller anyone
    function emergencyExit() external;

    /// @notice Sells the asset that no longer has a short: after guard(), emergencyExit(), closeAll(), or
    /// 30 minutes after a lost short or an unrepaired difference. Not while the position is repaired.
    /// @custom:caller anyone
    function sellAfterTrigger(uint256 maxAsset, uint256 minOut) external returns (uint256 usdg);

    /// @notice Reduces the short to the asset after an operator did not repair the difference for 30
    /// minutes. While an adjustment or alignment of an operator is open it only ends that one, so that a
    /// fill is not closed twice.
    /// @return commandId Zero when it only ended a command.
    /// @custom:caller anyone
    function publicAlign() external returns (uint256 commandId);

    /// @notice Sends the closing order again in an emergency, when reports say that it was not filled.
    /// @custom:caller anyone
    function repeatClose() external;

    /// @notice Records a status that changed by time or price.
    /// @custom:caller anyone
    function poke() external;

    // ---------------------------------------------------------------- admin

    /// @notice First deposit, once. Creates the Lighter account. Its shares can never be redeemed.
    /// @custom:caller admin
    function seed() external;

    /// @notice Closes the whole position at once.
    /// @custom:caller admin
    function closeAll() external;

    /// @notice Removes an operator at once, and asks Lighter to remove its API key. The role ends even
    /// when the command to Lighter fails.
    /// @custom:caller admin
    function revokeOperator(address operator) external;

    /// @notice Asks Lighter again to remove the API key of an operator that was revoked, while no active
    /// operator uses the slot. Anyone can call it.
    /// @dev During a pause only Admin can call it.
    /// @custom:caller anyone
    function removeRevokedKey(uint8 apiKeySlot) external;

    /// @notice Installs an operator with its API key.
    /// @dev 24 hour timelock only. Slots 4 to 254.
    /// @custom:caller timelock-24h
    function setOperator(address operator, uint8 apiKeySlot, bytes calldata publicKey) external;

    /// @notice Replaces the codec.
    /// @dev 72 hour timelock only.
    /// @custom:caller timelock-72h
    function setCodec(address codec) external;

    // ---------------------------------------------------------------- views

    /// @notice Value of the short at the current price: collateral, profit or loss, adjustment.
    /// @custom:caller view
    function equity() external view returns (int256);

    /// @notice Shares that own the books: total supply without shares leaving in the open round.
    /// @custom:caller view
    function effectiveSupply() external view returns (uint256);

    /// @notice Equity over the value of the short, 1e18 is 100%. The largest number without a short.
    /// @custom:caller view
    function marginRatio() external view returns (int256);

    /// @notice Asset price at which the books are at 2x, 8 decimals. Zero without a short.
    /// @custom:caller view
    function referencePrice() external view returns (uint256);

    /// @notice When the asset lost its short. A later reopening that fails does not change it. Zero when
    /// the asset matches.
    /// @custom:caller view
    function lostShortAt() external view returns (uint64);

    /// @notice When the hold for a difference between the asset and the short began, zero without it.
    /// @custom:caller view
    function positionHeldSince() external view returns (uint64);

    /// @custom:caller view
    function ticket(uint256 ticketId) external view returns (WithdrawalTicket memory);

    /// @notice Protocol fee in the vault and at Lighter, and the peak of the funding index above which
    /// the next fee is charged.
    /// @custom:caller view
    function fees() external view returns (uint256 cash, uint256 receivable, int256 peak);

    /// @notice Books of the part of the open round that enters or leaves.
    /// @custom:caller view
    function roundBooks() external view returns (Book memory entry, Book memory leaving);

    /// @custom:caller view
    function totalSent() external view returns (uint256);

    /// @custom:caller view
    function totalReceived() external view returns (uint256);

    /// @custom:caller view
    function lighterAccount() external view returns (uint48);

    /// @custom:caller view
    function codec() external view returns (address);
}

/// @notice Functions that the vault runs with the code of its third contract, on its own data: the
/// wind-down.
interface IVaultWindDown is IVaultEvents, IVaultErrors {
    /// @notice Ends the vault for good, after 14 days without a valid hourly report or after Lighter
    /// stopped.
    /// @custom:caller anyone
    function startWindDown() external;

    /// @notice Cancels orders, removes the API keys and closes the short of one account, while Lighter
    /// still runs.
    /// @custom:caller anyone
    function windDownClose(uint48 accountIndex) external;

    /// @notice Sells the asset in parts, near the Chainlink price.
    /// @custom:caller anyone
    function windDownSell(uint256 maxAsset, uint256 minOut) external returns (uint256 usdg);

    /// @notice Asks Lighter for money from any account of the vault.
    /// @custom:caller anyone
    function windDownWithdraw(uint48 accountIndex, uint256 amount) external;

    /// @notice Counts USDG that arrived and shares it among all shares. After 30 days also the asset
    /// that was not sold.
    /// @custom:caller anyone
    function windDownDistribute() external returns (uint256 usdg, uint256 asset);

    /// @notice Burns shares of the caller once and pays what they earned so far. Later arrivals are
    /// paid by calling it again with zero shares.
    /// @custom:caller anyone
    function windDownClaim(uint256 shares) external returns (uint256 usdg, uint256 asset);

    /// @notice Earned by one share in the wind-down: USD with 18 decimals, and the smallest unit of the
    /// asset per 1e18 shares with 18 more decimals.
    /// @custom:caller view
    function windDownPerShare() external view returns (uint256 usdg, uint256 asset);
}

/// @notice Holds the money, owns the Lighter account, keeps the books and is the FV token. One address,
/// with all functions of the three contracts of its code.
interface IGedhoVault is IVaultMain, IVaultExtension, IVaultWindDown {}
