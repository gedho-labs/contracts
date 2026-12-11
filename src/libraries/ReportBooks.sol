// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IVaultEvents} from "../interfaces/IGedhoVault.sol";
import {Book, Command, CommandKind, Fill, Report, ReportKind} from "../types/GedhoTypes.sol";
import {TicketLane, VaultState} from "../types/VaultState.sol";
import {BookMath} from "./BookMath.sol";
import {PositionMath} from "./PositionMath.sol";
import {TicketMath} from "./TicketMath.sol";

/// @notice What a report should show, and how an accepted report changes the books. Deployed on its
/// own, so that the vault stays below the size limit.
library ReportBooks {
    using BookMath for Book;
    using Checkpoints for Checkpoints.Trace208;
    using SafeCast for int256;
    using SafeCast for uint256;

    /// @notice What the vault knows beside its storage.
    struct Context {
        /// @dev Chainlink now, only read for an exceptional report.
        uint256 price;
        /// @dev Chainlink in the round of the liquidation, only read with one.
        uint256 roundPrice;
        /// @dev Shares that own the books of the vault.
        uint256 supply;
        uint256 scale;
        uint256 lot;
        uint256 liquidationMarginBps;
        /// @dev Chainlink, for the price of the round of a fill.
        IAggregatorV3 feed;
    }

    // ---------------------------------------------------------------- rules

    /// @notice What a fill adds to the report before. A cent without a size is not booked.
    function added(Command memory c, Fill memory f)
        internal
        pure
        returns (uint256 size, uint256 notional)
    {
        size = f.size - c.filledSize;
        if (size > 0 && f.notional > c.filledNotional) notional = f.notional - c.filledNotional;
    }

    /// @notice The margin of the books was so small that Lighter may have closed at any price.
    /// @param cash Cash the books expect before the forced closing.
    /// @param size Short of all books before it.
    function believable(int256 cash, uint256 size, uint256 price, uint256 scale, uint256 marginBps)
        internal
        pure
        returns (bool)
    {
        int256 value = BookMath.valueUp(size, price, scale);
        return (cash - value) * 10_000 <= marginBps.toInt256() * value;
    }

    /// @notice Commands whose fills are shared by all books by their short.
    function spreads(CommandKind kind) internal pure returns (bool) {
        return kind == CommandKind.Guard || closesAll(kind);
    }

    /// @notice Commands that close the whole position. Their order has no size.
    function closesAll(CommandKind kind) internal pure returns (bool) {
        return kind == CommandKind.EmergencyExit || kind == CommandKind.AdminClose
            || kind == CommandKind.WindDown;
    }

    // ---------------------------------------------------------------- what a report should show

    /// @notice Cash at Lighter that the books explain, with the money on its way from the report.
    function expectedCash(
        VaultState storage s,
        uint256 depositsCredited,
        uint256 withdrawalsExecuted
    ) public view returns (int256 cash) {
        cash = _atLighter(s.vault) + _atLighter(s.entry) + _atLighter(s.leaving);
        cash += (_unfilled(s) + s.feeReceivable).toInt256();
        cash -= s.totalSent.toInt256() - depositsCredited.toInt256();
        cash += s.totalReceived.toInt256() - withdrawalsExecuted.toInt256();
    }

    /// @notice The books after the fills and the funding of a report.
    /// @return shortSize All books, before the liquidated size. Negative when the fills do not fit a
    /// book.
    /// @return cash Before the liquidated notional and any loss.
    /// @return notional Larger short before and after the report, liquidation included, at `price`.
    function simulate(VaultState storage s, Report calldata r, uint256 price, uint256 scale)
        external
        view
        returns (int256 shortSize, int256 cash, uint256 notional)
    {
        int256[3] memory q = [
            s.vault.shortSize.toInt256(),
            s.entry.shortSize.toInt256(),
            s.leaving.shortSize.toInt256()
        ];
        int256 before = q[0] + q[1] + q[2];
        int256 shared;
        cash = expectedCash(s, r.depositsCredited, r.withdrawalsExecuted) + r.funding;
        for (uint256 i; i < r.fills.length; ++i) {
            Command memory c = s.command[r.fills[i].commandId];
            (uint256 size, uint256 value) = added(c, r.fills[i]);
            int256 change = c.opensShort ? size.toInt256() : -size.toInt256();
            cash += c.opensShort ? value.toInt256() : -value.toInt256();
            if (spreads(c.kind)) shared += change;
            else q[_bookIndex(c.kind)] += change;
        }
        shortSize = q[0] + q[1] + q[2] + shared;
        for (uint256 i; i < 3; ++i) {
            if (q[i] < 0) shortSize = SignedMath.min(shortSize, q[i]);
        }
        int256 left = shortSize - (r.liquidated ? r.liquidatedSize.toInt256() : int256(0));
        uint256 largest = SignedMath.max(before, SignedMath.max(left, 0)).toUint256();
        notional = BookMath.valueDown(largest, price, scale).toUint256();
    }

    // ---------------------------------------------------------------- changes

    /// @notice Applies an accepted report: fills, funding, forced closing, then for an exceptional report
    /// the books become equal to it. Funding comes before the loss, because the cash of the report holds
    /// it.
    function accept(VaultState storage s, Report calldata r, bool exceptional, Context memory x)
        external
    {
        _fill(s, r.fills, x);
        if (r.kind == ReportKind.Hourly) fund(s, r.time, r.funding, x.supply);
        if (r.liquidated) {
            uint256 loss = _liquidate(s, r, x, exceptional);
            s.lostShortAt = uint64(block.timestamp);
            emit IVaultEvents.Liquidated(r.time, r.liquidatedSize, r.liquidatedNotional, loss);
        }
        if (exceptional) {
            (int256 shortDelta, int256 cashDelta) = _reconcile(s, r, x.price, x.scale);
            emit IVaultEvents.BookReconciled(r.number, shortDelta, cashDelta);
        }
        s.withdrawalsExecuted = r.withdrawalsExecuted;
        s.reportTime = r.time;
        // The oracle accepts a report only after the time of the one before.
        s.withdrawalsExecutedAt
            .push(uint48(r.time), TicketMath.reportPoint(r.time, r.withdrawalsExecuted));
        emit IVaultEvents.ReportApplied(
            r.number, r.time, r.shortSize, r.cash, r.depositsCredited, r.withdrawalsExecuted
        );
        emit IVaultEvents.RoundBooksUpdated(s.entry, s.leaving);
    }

    /// @notice Funding of one hour. Every round book gets the part of its short. The vault gets the
    /// rest, and only that moves the index.
    function fund(VaultState storage s, uint64 hour, int256 funding, uint256 supply) public {
        Book storage entry = s.entry;
        Book storage leaving = s.leaving;
        uint256 total = s.vault.shortSize + entry.shortSize + leaving.shortSize;
        int256 rest = funding - _addRoundFunding(entry, funding, total);
        rest -= _addRoundFunding(leaving, funding, total);
        if (rest != funding) emit IVaultEvents.RoundBooksUpdated(entry, leaving);

        s.vault.addFunding(rest);
        s.fundingIndex += BookMath.mulDivFloor(rest, P.SHARE_PRICE_SCALE, supply);
        emit IVaultEvents.FundingApplied(hour, funding, rest, s.fundingIndex);
    }

    // ---------------------------------------------------------------- private

    function _addRoundFunding(Book storage b, int256 funding, uint256 total)
        private
        returns (int256 part)
    {
        if (b.shortSize == 0) return 0;
        part = BookMath.mulDivFloor(funding, b.shortSize, total);
        b.collateral += part;
    }

    /// @dev Books the fills on their commands and books. A close larger than the short of its book stops
    /// at zero; the command keeps the whole number.
    function _fill(VaultState storage s, Fill[] calldata fills, Context memory x) private {
        for (uint256 i; i < fills.length; ++i) {
            Fill calldata f = fills[i];
            Command storage c = s.command[f.commandId];
            (uint256 size, uint256 value) = added(c, f);
            if (size > 0) {
                // The cost counts for the part of the short that the vault closed or opened.
                uint256 own = size;
                uint256 ownValue = value;
                if (spreads(c.kind) && !c.opensShort) {
                    (own, ownValue) = _spread(s, size, value, 0, x.lot);
                } else {
                    Book storage b = _book(s, c.kind);
                    if (c.opensShort) b.openShort(size, value);
                    else b.closeShort(Math.min(size, b.shortSize), value);
                }
                if (_shortCostCounts(c.kind)) {
                    c.cost += _shortCost(c, own, ownValue, f.priceRoundId, x);
                }
                c.filledSize = f.size;
                c.filledNotional += value;
            }
            c.reported = f.done;
            emit IVaultEvents.CommandFilled(f.commandId, f.size, c.filledNotional, f.done);
        }
    }

    /// @dev The cost of these commands counts in the index, for the part of the vault. A reset bears its
    /// own cost, and the books of a round theirs. A wind-down has no index to protect.
    function _shortCostCounts(CommandKind kind) private pure returns (bool) {
        return kind == CommandKind.Adjust || kind == CommandKind.Align || kind == CommandKind.Reopen
            || kind == CommandKind.Guard || kind == CommandKind.EmergencyExit
            || kind == CommandKind.AdminClose;
    }

    /// @dev Cost of the part of an order that was filled against Chainlink in the round that the
    /// reporters named, which the oracle checked: sold for less or bought for more is a cost. Zero when
    /// Chainlink does not answer for the round.
    function _shortCost(
        Command storage c,
        uint256 size,
        uint256 notional,
        uint80 roundId,
        Context memory x
    ) private view returns (int256) {
        uint256 price;
        try x.feed.getRoundData(roundId) returns (uint80, int256 answer, uint256, uint256, uint80) {
            if (answer > 0) price = uint256(answer);
        } catch {}
        if (price == 0) return 0;
        return c.opensShort
            ? BookMath.valueUp(size, price, x.scale) - notional.toInt256()
            : notional.toInt256() - BookMath.valueDown(size, price, x.scale);
    }

    /// @dev Lighter reduced the short by itself. A loss is booked only when the margin of the books made
    /// the liquidation believable, or when the report is exceptional.
    function _liquidate(VaultState storage s, Report calldata r, Context memory x, bool exceptional)
        private
        returns (uint256 loss)
    {
        int256 cash = expectedCash(s, r.depositsCredited, r.withdrawalsExecuted);
        uint256 total = s.vault.shortSize + s.entry.shortSize + s.leaving.shortSize;
        if (exceptional || believable(cash, total, x.roundPrice, x.scale, x.liquidationMarginBps)) {
            int256 left = cash - r.liquidatedNotional.toInt256();
            if (left > r.cash) loss = (left - r.cash).toUint256();
        }
        _spread(s, r.liquidatedSize, r.liquidatedNotional, loss, x.lot);
    }

    /// @dev Makes the books equal to an exceptional report. The unknown short counts at `price`, and the
    /// rest of the difference in cash is shared by all books by their short.
    /// @return shortDelta Short of the report minus that of the books.
    /// @return cashDelta Cash of the report minus what the books expect.
    function _reconcile(VaultState storage s, Report calldata r, uint256 price, uint256 scale)
        private
        returns (int256 shortDelta, int256 cashDelta)
    {
        uint256 total = s.vault.shortSize + s.entry.shortSize + s.leaving.shortSize;
        shortDelta = r.shortSize.toInt256() - total.toInt256();
        cashDelta = r.cash - expectedCash(s, r.depositsCredited, r.withdrawalsExecuted);
        int256 moved;
        if (shortDelta < 0) {
            uint256 size = (-shortDelta).toUint256();
            uint256 used;
            (size, used) = _shrink(s.leaving, size, price, scale, used);
            (size, used) = _shrink(s.vault, size, price, scale, used);
            (size, used) = _shrink(s.entry, size, price, scale, used);
            moved = -used.toInt256();
        } else if (shortDelta > 0) {
            uint256 size = shortDelta.toUint256();
            uint256 room;
            if (s.entryCommand != 0) {
                room = Math.saturatingSub(s.command[s.entryCommand].size, s.entry.shortSize);
            }
            uint256 toEntry = Math.min(room, size);
            moved = _grow(s.entry, toEntry, price, scale)
                + _grow(s.vault, size - toEntry, price, scale);
        }
        _share(s, cashDelta - moved);
    }

    /// @dev Money of the book at Lighter.
    function _atLighter(Book storage b) private view returns (int256) {
        return b.collateral + b.shortNotional + b.adjustment + b.boxReceivable;
    }

    /// @dev Tickets that pay others and wait for money from Lighter.
    function _unfilled(VaultState storage s) private view returns (uint256 total) {
        if (s.seriesTicket != 0) {
            total = s.ticket[s.seriesTicket].amount - s.ticket[s.seriesTicket].received;
        }
        TicketLane storage lane = s.queueTickets;
        for (uint256 i = lane.head; i < lane.ids.length; ++i) {
            total += s.ticket[lane.ids[i]].amount - s.ticket[lane.ids[i]].received;
        }
    }

    function _bookIndex(CommandKind kind) private pure returns (uint256) {
        if (kind == CommandKind.Entry) return 1;
        if (kind == CommandKind.Exit) return 2;
        return 0;
    }

    function _book(VaultState storage s, CommandKind kind) private view returns (Book storage) {
        if (kind == CommandKind.Entry) return s.entry;
        if (kind == CommandKind.Exit) return s.leaving;
        return s.vault;
    }

    /// @dev Shares a reduction of the short by the short of each book. The part of a round book is
    /// rounded down to a lot. The rest goes to the vault up to its short, then to the leaving book, then
    /// to the entry book. Notional and loss follow the size; round books bear them rounded up.
    /// @return toVault Short that the vault closed, and the notional that went with it.
    function _spread(
        VaultState storage s,
        uint256 size,
        uint256 notional,
        uint256 loss,
        uint256 lot
    ) private returns (uint256 toVault, uint256 vaultNotional) {
        Book storage v = s.vault;
        Book storage e = s.entry;
        Book storage l = s.leaving;
        if (v.shortSize + e.shortSize + l.shortSize == 0) return (0, 0);
        uint256 toEntry;
        uint256 toLeaving;
        (toVault, toEntry, toLeaving) =
            PositionMath.share(size, v.shortSize, e.shortSize, l.shortSize, lot);
        size = toVault + toEntry + toLeaving;

        (uint256 nEntry, uint256 lossEntry) = _cut(e, toEntry, size, notional, loss, 0, 0);
        (uint256 nLeaving, uint256 lossLeaving) =
            _cut(l, toLeaving, size, notional, loss, nEntry, lossEntry);
        vaultNotional = notional - nEntry - nLeaving;
        v.closeShort(toVault, vaultNotional);
        v.adjustment -= (loss - lossEntry - lossLeaving).toInt256();
    }

    /// @dev Closes `part` of `size` in a round book, with its part of the notional and the loss, never
    /// more than another book left of them.
    function _cut(
        Book storage b,
        uint256 part,
        uint256 size,
        uint256 notional,
        uint256 loss,
        uint256 notionalTaken,
        uint256 lossTaken
    ) private returns (uint256 n, uint256 lost) {
        if (part == 0) return (0, 0);
        n = Math.min(
            notional - notionalTaken, Math.mulDiv(notional, part, size, Math.Rounding.Ceil)
        );
        lost = Math.min(loss - lossTaken, Math.mulDiv(loss, part, size, Math.Rounding.Ceil));
        b.closeShort(part, n);
        b.adjustment -= lost.toInt256();
    }

    /// @dev Takes up to `size` of the short of the book at `price`.
    /// @return left Size still to take.
    /// @return value `value` with the value taken.
    function _shrink(Book storage b, uint256 size, uint256 price, uint256 scale, uint256 value)
        private
        returns (uint256 left, uint256)
    {
        uint256 part = Math.min(size, b.shortSize);
        int256 worth = BookMath.valueUp(part, price, scale);
        b.closeShort(part, worth.toUint256());
        return (size - part, value + worth.toUint256());
    }

    function _grow(Book storage b, uint256 size, uint256 price, uint256 scale)
        private
        returns (int256 worth)
    {
        worth = BookMath.valueDown(size, price, scale);
        b.openShort(size, worth.toUint256());
    }

    /// @dev Losses go to the adjustment, gains to the collateral, each book by its short. Without a
    /// short the vault takes all of it.
    function _share(VaultState storage s, int256 amount) private {
        uint256 total = s.vault.shortSize + s.entry.shortSize + s.leaving.shortSize;
        int256 toEntry;
        int256 toLeaving;
        if (total != 0) {
            toEntry = BookMath.mulDivFloor(amount, s.entry.shortSize, total);
            toLeaving = BookMath.mulDivFloor(amount, s.leaving.shortSize, total);
        }
        _take(s.entry, toEntry);
        _take(s.leaving, toLeaving);
        _take(s.vault, amount - toEntry - toLeaving);
    }

    function _take(Book storage b, int256 amount) private {
        if (amount < 0) b.adjustment += amount;
        else b.collateral += amount;
    }
}
