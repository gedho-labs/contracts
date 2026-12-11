// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IVaultEvents} from "../interfaces/IGedhoVault.sol";
import {Book, Status, WithdrawalPurpose, WithdrawalTicket} from "../types/GedhoTypes.sol";
import {TicketLane, VaultState} from "../types/VaultState.sol";
import {BookMath} from "./BookMath.sol";

/// @notice How money from Lighter fills the withdrawal tickets of the vault. Deployed on its own, so
/// that the vault stays below the size limit. The vault moves the money.
library TicketMath {
    using Checkpoints for Checkpoints.Trace208;
    using SafeCast for uint256;

    /// @notice Money that `collect()` books, and who gets it.
    struct Arrival {
        /// @dev Booked as received from Lighter.
        uint256 amount;
        uint256 seriesId;
        uint256 toSeries;
        /// @dev Part of `toSeries` that the vault paid from cash it already had.
        uint256 fromCash;
        uint256 toQueue;
        /// @dev Tickets of the queue and their parts.
        uint256[] filled;
        uint256[] parts;
        /// @dev Paid to the queue from capital in the vault, without a short.
        uint256 fromCapital;
        uint256[] filledFromCapital;
        uint256[] partsFromCapital;
    }

    function open(VaultState storage s, WithdrawalPurpose purpose, uint256 ref, uint256 amount)
        public
        returns (uint256 ticketId)
    {
        ticketId = ++s.tickets;
        s.ticket[ticketId] = WithdrawalTicket(purpose, ref, amount, 0);
        emit IVaultEvents.WithdrawalRequested(ticketId, purpose, ref, amount);
    }

    /// @notice Counts a withdrawal from the main account that Lighter accepted.
    function recordAsked(VaultState storage s, uint256 amount) public {
        Checkpoints.Trace208 storage asked = s.withdrawalsAsked;
        asked.push(uint48(block.timestamp), asked.latest() + amount.toUint208());
    }

    /// @notice What a report keeps for retries: the withdrawals that Lighter executed by its time, and the
    /// time itself, in one value.
    function reportPoint(uint64 time, uint256 executed) internal pure returns (uint208) {
        return (uint208(executed.toUint160()) << 48) | time;
    }

    /// @notice Most that one call may ask again. Missing is what the tickets still wait for, less what the
    /// last report shows executed and not collected, less what is still on its way. On its way counts from
    /// the last report at or before an hour before the last report: what was asked since that report's
    /// time, less what the reports show executed since then. Half of it, so that a row of calls always holds
    /// an amount that fits the free balance at Lighter.
    function retryLimit(VaultState storage s) external view returns (uint256) {
        uint256 waiting =
            _waiting(s, s.ownTickets) + _waiting(s, s.queueTickets) + _waiting(s, s.feeTickets);
        uint256 series = s.seriesTicket;
        if (series != 0) waiting += s.ticket[series].amount - s.ticket[series].received;

        // The report that both sides count from; zero before any, so everything counts.
        uint256 since = Math.saturatingSub(s.reportTime, P.RETRY_AFTER);
        uint256 point = s.withdrawalsExecutedAt.upperLookupRecent(uint48(since));
        uint256 from = uint48(point);
        Checkpoints.Trace208 storage asked = s.withdrawalsAsked;
        uint256 recent = asked.latest();
        if (from != 0) recent -= asked.upperLookupRecent(uint48(from - 1));
        uint256 executed = s.withdrawalsExecuted;
        uint256 onItsWay = Math.saturatingSub(recent, Math.saturatingSub(executed, point >> 48));
        uint256 missing =
            Math.saturatingSub(waiting, Math.saturatingSub(executed, s.totalReceived) + onItsWay);
        return missing <= P.RETRY_WHOLE ? missing : missing / 2;
    }

    /// @notice Takes a series payment out of the Funding Box. What the box does not have in the vault
    /// comes from the capital in the vault, and the capital gets what the box has at Lighter instead. The
    /// rest waits in a ticket, first for money of the box that was already asked for.
    /// @return paid The part that is in the vault.
    /// @return ticketId Ticket for the rest, zero without one.
    /// @return notAsked Part of the rest that must still be asked from Lighter.
    function paySeries(VaultState storage s, uint256 seriesId, uint256 usdg)
        external
        returns (uint256 paid, uint256 ticketId, uint256 notAsked)
    {
        Book storage b = s.vault;
        uint256 fromBox = Math.min(b.boxCash, usdg);
        uint256 fromCapital = Math.min(b.capitalCash, usdg - fromBox);
        b.boxCash -= fromBox;
        b.boxReceivable -= (usdg - fromBox).toInt256();
        b.capitalCash -= fromCapital;
        b.collateral += fromCapital.toInt256();
        paid = fromBox + fromCapital;
        if (paid == usdg) return (paid, 0, 0);
        (ticketId, notAsked) =
            _openFromBox(s, WithdrawalPurpose.SeriesPayment, seriesId, usdg - paid);
        s.seriesTicket = ticketId;
    }

    /// @notice Moves the whole Funding Box into the capital, for a reset. Money of the box that was asked
    /// from Lighter and has not arrived becomes money that the capital waits for.
    function boxToCapital(VaultState storage s) external {
        Book storage b = s.vault;
        b.capitalCash += b.boxCash;
        b.boxCash = 0;
        b.collateral += b.boxReceivable;
        b.boxReceivable = 0;
        s.capitalOpen += s.sweepsOpen;
        s.sweepsOpen = 0;
        TicketLane storage lane = s.ownTickets;
        for (uint256 i = lane.head; i < lane.ids.length; ++i) {
            WithdrawalTicket storage t = s.ticket[lane.ids[i]];
            if (t.purpose == WithdrawalPurpose.FundingSweep) t.purpose = WithdrawalPurpose.Capital;
        }
    }

    /// @notice Charges the protocol fee of a series at its settlement (BookMath.chargeFee). The index falls
    /// by it, and the peak becomes the index after it when that is higher. The part at Lighter waits in a
    /// ticket of its own, first for money of the box that was already asked for.
    /// @return ticketId Ticket for the part at Lighter, zero without one.
    /// @return notAsked Part of it that must still be asked from Lighter.
    function chargeFee(
        VaultState storage s,
        uint256 seriesId,
        uint256 rate,
        int256 indexAtOpen,
        uint256 supply
    ) external returns (uint256 ticketId, uint256 notAsked) {
        int256 index = s.fundingIndex;
        int256 peak = s.feePeak;
        (uint256 fee, uint256 fromCash, uint256 drop) =
            BookMath.chargeFee(s.vault, index, SignedMath.max(indexAtOpen, peak), rate, supply);
        index -= drop.toInt256();
        s.fundingIndex = index;
        if (index > peak) s.feePeak = index;
        if (fee == 0) return (0, 0);
        s.feeCash += fromCash;
        uint256 atLighter = fee - fromCash;
        s.feeReceivable += atLighter;
        emit IVaultEvents.FeeCharged(seriesId, fee, fromCash, index);
        if (atLighter == 0) return (0, 0);
        (ticketId, notAsked) = _openFromBox(s, WithdrawalPurpose.FeeWithdrawal, seriesId, atLighter);
        s.feeTickets.ids.push(ticketId);
    }

    /// @notice Fills the tickets with what arrived, in their order.
    /// @param reserved Capital that stays in the vault.
    function collect(VaultState storage s, uint256 arrived, uint256 reserved)
        external
        returns (Arrival memory a)
    {
        a.seriesId = s.ticket[s.seriesTicket].ref;
        a.toSeries = _fillSeriesTicket(s, arrived);
        a.amount = a.toSeries;
        s.totalReceived += a.toSeries;
        uint256 count;
        (a.toQueue, count, a.filled, a.parts) = _fillQueueTickets(s, arrived - a.amount, false);
        a.amount += a.toQueue;
        // In a wind-down the rest is for all shares together.
        if (s.baseStatus == Status.WindDown) return a;
        (uint256 own, uint256 ownCount) =
            _fillOwnTickets(s, arrived - a.amount, P.MAX_TICKETS_FILLED - count);
        a.amount += own;
        a.amount += _fillFeeTickets(s, arrived - a.amount, P.MAX_TICKETS_FILLED - count - ownCount);
        a.fromCash = _fillSeriesTicketFromCash(s, reserved);
        a.toSeries += a.fromCash;
        // Without a short, Lighter may be empty after a liquidation.
        if (s.baseStatus == Status.NoShort) {
            uint256 free = Math.saturatingSub(s.vault.capitalCash, reserved);
            (a.fromCapital,, a.filledFromCapital, a.partsFromCapital) =
                _fillQueueTickets(s, free, true);
        }
        a.amount += _takeUnaskedWithdrawals(s, arrived - a.amount);
    }

    /// @dev Ticket for money of the box at Lighter, which no longer belongs to the box.
    function _openFromBox(
        VaultState storage s,
        WithdrawalPurpose purpose,
        uint256 ref,
        uint256 amount
    ) private returns (uint256 ticketId, uint256 notAsked) {
        ticketId = open(s, purpose, ref, amount);
        notAsked = amount - _convertSweeps(s, ticketId, amount);
    }

    /// @dev Money of the box that was already asked for and has not arrived goes to the ticket. The oldest
    /// first, because it arrives first.
    function _convertSweeps(VaultState storage s, uint256 toTicket, uint256 needed)
        private
        returns (uint256 converted)
    {
        TicketLane storage lane = s.ownTickets;
        uint256 end = lane.ids.length;
        for (uint256 i = lane.head; i < end && converted < needed; ++i) {
            WithdrawalTicket storage t = s.ticket[lane.ids[i]];
            if (t.purpose != WithdrawalPurpose.FundingSweep) continue;
            uint256 part = Math.min(needed - converted, t.amount - t.received);
            if (part == 0) continue;
            converted += part;
            t.amount -= part;
            emit IVaultEvents.TicketConverted(lane.ids[i], toTicket, part);
            if (i == lane.head && t.amount == t.received) lane.head = i + 1;
        }
        s.sweepsOpen -= converted;
    }

    /// @param fromCapital The money is capital in the vault, not an arrival. The capital gets what the
    /// tickets have at Lighter instead.
    /// @return used Money for the queue.
    /// @return count Number of tickets that got money.
    /// @return filled Those tickets.
    /// @return parts Their money.
    function _fillQueueTickets(VaultState storage s, uint256 money, bool fromCapital)
        private
        returns (uint256 used, uint256 count, uint256[] memory filled, uint256[] memory parts)
    {
        TicketLane storage lane = s.queueTickets;
        uint256 end = Math.min(lane.ids.length, lane.head + P.MAX_TICKETS_FILLED);
        filled = new uint256[](end - lane.head);
        parts = new uint256[](filled.length);
        while (used < money && lane.head < end) {
            uint256 ticketId = lane.ids[lane.head];
            WithdrawalTicket storage t = s.ticket[ticketId];
            uint256 part = Math.min(money - used, t.amount - t.received);
            used += part;
            t.received += part;
            bool complete = t.received == t.amount;
            if (complete) ++lane.head;
            (filled[count], parts[count]) = (ticketId, part);
            ++count;
            emit IVaultEvents.TicketFilled(ticketId, part, complete);
        }
        assembly ("memory-safe") {
            mstore(filled, count)
            mstore(parts, count)
        }
        if (!fromCapital) {
            s.totalReceived += used;
        } else {
            s.vault.capitalCash -= used;
            s.vault.collateral += used.toInt256();
        }
    }

    function _fillSeriesTicket(VaultState storage s, uint256 money) private returns (uint256 part) {
        uint256 ticketId = s.seriesTicket;
        if (ticketId == 0) return 0;
        WithdrawalTicket storage t = s.ticket[ticketId];
        part = Math.min(money, t.amount - t.received);
        if (part == 0) return 0;
        t.received += part;
        bool complete = t.received == t.amount;
        if (complete) s.seriesTicket = 0;
        emit IVaultEvents.TicketFilled(ticketId, part, complete);
    }

    /// @dev Yield does not wait for Lighter when the vault has the money. The box, or the capital, gets what
    /// is still at Lighter instead.
    function _fillSeriesTicketFromCash(VaultState storage s, uint256 reserved)
        private
        returns (uint256 filled)
    {
        Book storage b = s.vault;
        uint256 free = Math.saturatingSub(b.capitalCash, reserved);
        filled = _fillSeriesTicket(s, b.boxCash + free);
        uint256 fromBox = Math.min(b.boxCash, filled);
        uint256 fromCapital = filled - fromBox;
        b.boxCash -= fromBox;
        b.boxReceivable += fromBox.toInt256();
        b.capitalCash -= fromCapital;
        b.collateral += fromCapital.toInt256();
    }

    /// @return used Money for the tickets.
    /// @return filled Number of tickets that got money.
    function _fillOwnTickets(VaultState storage s, uint256 money, uint256 count)
        private
        returns (uint256 used, uint256 filled)
    {
        TicketLane storage lane = s.ownTickets;
        uint256 end = Math.min(lane.ids.length, lane.head + count);
        while (used < money && lane.head < end) {
            ++filled;
            uint256 ticketId = lane.ids[lane.head];
            WithdrawalTicket storage t = s.ticket[ticketId];
            uint256 part = Math.min(money - used, t.amount - t.received);
            used += part;
            t.received += part;
            bool complete = t.received == t.amount;
            if (complete) ++lane.head;
            if (t.purpose == WithdrawalPurpose.Capital) {
                s.capitalOpen -= part;
                s.vault.collateral -= part.toInt256();
                s.vault.capitalCash += part;
            } else {
                s.sweepsOpen -= part;
                s.vault.boxReceivable -= part.toInt256();
                s.vault.boxCash += part;
            }
            // Nothing is left of a sweep that became part of a series payment.
            if (part != 0) emit IVaultEvents.TicketFilled(ticketId, part, complete);
        }
        s.totalReceived += used;
    }

    /// @dev The fee moves from Lighter into the vault, and stays out of the books.
    function _fillFeeTickets(VaultState storage s, uint256 money, uint256 count)
        private
        returns (uint256 used)
    {
        TicketLane storage lane = s.feeTickets;
        uint256 end = Math.min(lane.ids.length, lane.head + count);
        while (used < money && lane.head < end) {
            uint256 ticketId = lane.ids[lane.head];
            WithdrawalTicket storage t = s.ticket[ticketId];
            uint256 part = Math.min(money - used, t.amount - t.received);
            used += part;
            t.received += part;
            bool complete = t.received == t.amount;
            if (complete) ++lane.head;
            // Nothing is left of a fee whose money was a sweep that is still on its way.
            if (part != 0) emit IVaultEvents.TicketFilled(ticketId, part, complete);
        }
        s.feeReceivable -= used;
        s.feeCash += used;
        s.totalReceived += used;
    }

    /// @dev What the tickets of a lane still wait for.
    function _waiting(VaultState storage s, TicketLane storage lane)
        private
        view
        returns (uint256 sum)
    {
        for (uint256 i = lane.head; i < lane.ids.length; ++i) {
            WithdrawalTicket storage t = s.ticket[lane.ids[i]];
            sum += t.amount - t.received;
        }
    }

    /// @dev Withdrawals that reports have seen and no ticket explains become capital. What is above them
    /// is a gift and belongs to no book.
    function _takeUnaskedWithdrawals(VaultState storage s, uint256 money)
        private
        returns (uint256 taken)
    {
        // Money left beside an open ticket belongs to it, and the next call fills it.
        if (s.ownTickets.head < s.ownTickets.ids.length) return 0;
        if (s.queueTickets.head < s.queueTickets.ids.length) return 0;
        if (s.feeTickets.head < s.feeTickets.ids.length) return 0;
        taken = Math.min(money, Math.saturatingSub(s.withdrawalsExecuted, s.totalReceived));
        s.totalReceived += taken;
        s.vault.collateral -= taken.toInt256();
        s.vault.capitalCash += taken;
    }
}
