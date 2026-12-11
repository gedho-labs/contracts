// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

import {IGedhoControl} from "../interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {Book, Command, Status, WithdrawalTicket} from "./GedhoTypes.sol";

/// @notice Contracts the vault works with. They change only with an upgrade.
struct VaultAddresses {
    IGedhoMarket market;
    IGedhoControl control;
    address queue;
    address series;
    address oracle;
    address lighter;
    address swapRouter;
    address poolFactory;
    address positionManager;
}

/// @notice Everything the vault stores besides the token. In one struct, so that libraries can work on
/// it. Both contracts of the code of the vault keep it at the same slot (VaultBase).
struct VaultState {
    Book vault;
    /// @dev Parts of the open round.
    Book entry;
    Book leaving;
    /// @dev Shares of the book that is leaving.
    uint256 leavingShares;
    /// @dev Command of the open entry, zero without one, its round, and the price of the round.
    uint256 entryCommand;
    uint64 entryHour;
    uint256 entryPrice;
    /// @dev Command of the open exit, zero without one, and its round.
    uint256 exitCommand;
    uint64 exitHour;
    /// @dev USD for one share with 18 decimals, since the start.
    int256 fundingIndex;
    /// @dev Last positive Chainlink price that was seen, 8 decimals.
    uint256 lastPrice;
    /// @dev Every deposit to Lighter.
    uint256 totalSent;
    /// @dev USDG from Lighter that is in a book or was paid out.
    uint256 totalReceived;
    /// @dev From the last report.
    uint256 withdrawalsExecuted;
    /// @dev Number of tickets. The first one is 1.
    uint256 tickets;
    mapping(uint256 ticketId => WithdrawalTicket) ticket;
    /// @dev Tickets whose money stays in the vault.
    TicketLane ownTickets;
    /// @dev Tickets whose money goes to the queue.
    TicketLane queueTickets;
    /// @dev Ticket for the Yield of the last series, zero when all of it was paid.
    uint256 seriesTicket;
    /// @dev Part of the Funding Box that was asked from Lighter and has not arrived.
    uint256 sweepsOpen;
    /// @dev Number of commands. The first one is 1.
    uint256 commands;
    mapping(uint256 commandId => Command) command;
    /// @dev Commands that are not finished, in no order.
    uint256[] openCommands;
    address codec;
    Status baseStatus;
    uint48 lighterAccount;
    uint64 seededAt;
    /// @dev Hold reasons that last until something ends them. Lateness and price are not stored.
    uint256 holds;
    /// @dev Hour of the last accepted hourly report, the hour of the seed before the first one.
    uint64 reportedHour;
    uint64 positionHeldSince;
    uint64 lostShortAt;
    /// @dev Active operators. A revoked slot stays marked until an operator uses it again.
    mapping(address account => bool) operator;
    mapping(address account => uint8) operatorSlot;
    mapping(uint8 slot => address) slotOperator;
    mapping(uint8 slot => bool) revokedSlot;
    /// @dev Highest funding index after a settlement. Never falls. A fee is only charged above it.
    int256 feePeak;
    /// @dev Protocol fee in the vault, and at Lighter. In no book and in no formula of the users.
    uint256 feeCash;
    uint256 feeReceivable;
    /// @dev Tickets of the protocol fee, filled after all others.
    TicketLane feeTickets;
    /// @dev A reset, or an opening at 2x, was filled completely since the last settlement or change of
    /// the base status.
    bool seriesReady;
    /// @dev The box was moved into the capital for a reset that has not ended.
    bool resetPrepared;
    /// @dev The last opening was as large as 2x needs.
    bool reopenFull;
    /// @dev Capital kept to buy the asset of the reset.
    uint256 resetReserve;
    /// @dev Capital tickets of a reset that Lighter has not paid yet.
    uint256 capitalOpen;
    /// @dev Wind-down: when it started, and the shares that share everything from then on.
    uint64 windDownAt;
    uint256 windDownSupply;
    /// @dev USDG and asset given to the shares so far, and the part of each that was paid.
    uint256 windDownUsdg;
    uint256 windDownAsset;
    uint256 windDownUsdgPaid;
    uint256 windDownAssetPaid;
    mapping(address owner => WindDownShare) windDownShares;
    /// @dev Moment of the last accepted report, of any kind.
    uint64 reportTime;
    /// @dev Every withdrawal from the main account that Lighter accepted, added up, by moment.
    Checkpoints.Trace208 withdrawalsAsked;
    /// @dev `withdrawalsExecuted` and the time of every accepted report, by that time (TicketMath.reportPoint).
    Checkpoints.Trace208 withdrawalsExecutedAt;
}

/// @notice What one owner burned in the wind-down, and what it was paid for them.
struct WindDownShare {
    uint256 burned;
    uint256 usdg;
    uint256 asset;
}

/// @notice Tickets that are filled in the order of their number.
struct TicketLane {
    uint256[] ids;
    /// @dev Position of the first ticket that may not be full.
    uint256 head;
}
