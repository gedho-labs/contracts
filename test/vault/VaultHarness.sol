// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC5267} from "@openzeppelin/contracts/interfaces/IERC5267.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {BookMath} from "../../src/libraries/BookMath.sol";
import {ReportBooks} from "../../src/libraries/ReportBooks.sol";
import {TicketMath} from "../../src/libraries/TicketMath.sol";
import {Book, Command, HoldReason, Status, WithdrawalPurpose} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultBase} from "../../src/vault/VaultBase.sol";
import {VaultMain} from "../../src/vault/VaultMain.sol";
import {VaultHooks} from "./VaultHooks.sol";

/// @notice Functions that only the harness has.
interface IVaultHelpers {
    function setGoodPrice(uint256 price) external;
    function setPoolPrice(uint256 price) external;
    function useRealPrice() external;
    function setHeld(bool held_) external;
    function setLatenessCounts(bool counts) external;
    function forceOperator(address account, bool active) external;
    function setReadyForSeries(bool ready) external;
    function useRealRules() external;
    function judge() external;
    function issueCommand(Command calldata c) external returns (uint256);
    function closeCommand(uint256 commandId) external;
    function setCommand(uint256 commandId, Command calldata c) external;
    function fillEntry(uint256 size, uint256 notional, bool done) external;
    function tradeEntryAsset(bool sold, uint256 amount, uint256 usdgAmount) external;
    function entryCommand() external view returns (uint256);
    function fillExit(uint256 size, uint256 notional, bool done) external;
    function sellExitAsset(uint256 amount, uint256 usdgAmount) external;
    function exitCommand() external view returns (uint256);
    function leavingShares() external view returns (uint256);
    function setOpenCommands(uint256[] calldata commands) external;
    function setReservedCapital(uint256 amount) external;
    function setDepositForbidden(bool forbidden) external;
    function setBook(Book calldata b) external;
    function setRoundBooks(Book calldata entry, Book calldata leaving, uint256 leavingShares)
        external;
    function setFundingIndex(int256 index) external;
    function mint(address to, uint256 shares) external;
    function openShort(uint256 size, uint256 notional) external;
    function closeShort(uint256 size, uint256 notional) external;
    function recordBook() external;
    function applyFunding(uint64 hour, int256 funding) external;
    function chargeCost(uint256 commandId, int256 cost) external;
    function sendCommand(bytes calldata data) external;
    function trySendCommand(bytes calldata data) external returns (bool);
    function setBaseStatus(Status status_) external;
    function openCapitalTicket(uint256 amount) external returns (uint256 ticketId);
    function askForQueue(WithdrawalPurpose purpose, uint64 roundHour, uint256 amount) external;
    function tickets() external view returns (uint256);
    function seriesTicket() external view returns (uint256);
    function sweepsOpen() external view returns (uint256);
    function setWithdrawalsExecuted(uint256 amount) external;
    function recordReport(uint64 time, uint256 withdrawalsExecuted) external;
    function reportTime() external view returns (uint64);
    function withdrawalsExecutedAt(uint64 time) external view returns (uint256);
    function forceCodec(address codec_) external;
    function forceFee(uint256 cash, uint256 receivable) external returns (uint256 ticketId);
    function addFeeTicket(uint256 amount) external;
    function openSeriesTicket(uint256 amount) external;
}

/// @notice The vault and its harness at one address, as tests use them.
interface IVaultHarness is IGedhoVault, IERC5267, IVaultHelpers {}

/// @notice The vault as far as it is written, with its internal functions open to tests. Its other code is
/// ExtensionHarness and WindDownHarness. VaultSize measures the vault without them.
contract VaultHarness is VaultMain, VaultHooks, IVaultHelpers {
    using BookMath for Book;
    using Checkpoints for Checkpoints.Trace208;

    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultBase(a)
        VaultMain(extension, windDown)
    {}

    // The extension has the same, on the same storage.
    function _goodPrice() internal view override returns (uint256) {
        return realPrice ? super._goodPrice() : goodPrice;
    }

    /// @dev The good price, unless a test set another.
    function _poolPrice() internal view override returns (uint256) {
        if (realPrice) return super._poolPrice();
        return poolPriceSet ? poolPrice : goodPrice;
    }

    /// @dev Suites without reports do not count lateness.
    function _holdReasons() internal view override returns (uint256 reasons) {
        reasons = super._holdReasons();
        if (!latenessCounts) reasons &= ~HoldReason.REPORT_LATE;
    }

    function _needReset() internal virtual override {
        super._needReset();
        readyForSeries_ = false;
    }

    function _reservedCapital() internal view override returns (uint256) {
        return Math.max(super._reservedCapital(), reservedCapital);
    }

    function setGoodPrice(uint256 price) external {
        goodPrice = price;
    }

    function setPoolPrice(uint256 price) external {
        poolPrice = price;
        poolPriceSet = true;
    }

    function useRealPrice() external {
        realPrice = true;
    }

    function assetPrice() external view override returns (uint256) {
        if (realPrice) return _assetPrice();
        if (goodPrice == 0) revert PriceStale(0);
        return goodPrice;
    }

    /// @dev A hold that only a test ends.
    function setHeld(bool held_) external {
        if (held_) _state().holds |= HoldReason.REPORT_MISMATCH;
        else _state().holds &= ~HoldReason.REPORT_MISMATCH;
    }

    function setLatenessCounts(bool counts) external {
        latenessCounts = counts;
    }

    function forceOperator(address account, bool active) external {
        _state().operator[account] = active;
    }

    function readyForSeries() external view override returns (bool) {
        return realRules ? _readyForSeries() : readyForSeries_;
    }

    function useRealRules() external {
        realRules = true;
    }

    function judge() external {
        _judge();
    }

    function setReadyForSeries(bool ready) external {
        readyForSeries_ = ready;
    }

    /// @dev Commands that only exist in this list.
    function issueCommand(Command calldata c) external returns (uint256) {
        return _issueCommand(c);
    }

    function closeCommand(uint256 commandId) external {
        _closeCommand(commandId);
    }

    function setCommand(uint256 commandId, Command calldata c) external {
        _state().command[commandId] = c;
    }

    /// @dev What reports will do: fills of the entry order.
    function fillEntry(uint256 size, uint256 notional, bool done) external {
        Command storage c = _state().command[_state().entryCommand];
        c.filledSize += size;
        c.filledNotional += notional;
        c.reported = done;
        _state().entry.openShort(size, notional);
    }

    /// @dev What a swap will do for the entry. The test moves the tokens.
    function tradeEntryAsset(bool sold, uint256 amount, uint256 usdgAmount) external {
        Command storage c = _state().command[_state().entryCommand];
        c.assetTraded += amount;
        c.usdgTraded += usdgAmount;
        Book storage e = _state().entry;
        if (sold) {
            e.asset -= amount;
            e.capitalCash += usdgAmount;
        } else {
            e.asset += amount;
            e.capitalCash -= usdgAmount;
        }
    }

    function entryCommand() external view returns (uint256) {
        return _state().entryCommand;
    }

    /// @dev What reports will do: fills of the exit order.
    function fillExit(uint256 size, uint256 notional, bool done) external {
        Command storage c = _state().command[_state().exitCommand];
        c.filledSize += size;
        c.filledNotional += notional;
        c.reported = done;
        _state().leaving.closeShort(size, notional);
    }

    /// @dev What a swap will do for the exit: it sells the asset. The test moves the tokens.
    function sellExitAsset(uint256 amount, uint256 usdgAmount) external {
        Command storage c = _state().command[_state().exitCommand];
        c.assetTraded += amount;
        c.usdgTraded += usdgAmount;
        _state().leaving.asset -= amount;
        _state().leaving.capitalCash += usdgAmount;
    }

    function exitCommand() external view returns (uint256) {
        return _state().exitCommand;
    }

    function leavingShares() external view returns (uint256) {
        return _state().leavingShares;
    }

    function setOpenCommands(uint256[] calldata commands) external {
        _state().openCommands = commands;
    }

    function setReservedCapital(uint256 amount) external {
        reservedCapital = amount;
    }

    function setDepositForbidden(bool forbidden) external {
        depositForbidden = forbidden;
    }

    function setBook(Book calldata b) external {
        _state().vault = b;
    }

    function setRoundBooks(Book calldata entry, Book calldata leaving, uint256 leavingShares)
        external
    {
        _state().entry = entry;
        _state().leaving = leaving;
        _state().leavingShares = leavingShares;
    }

    function setFundingIndex(int256 index) external {
        _state().fundingIndex = index;
    }

    function mint(address to, uint256 shares) external {
        _mint(to, shares);
    }

    function openShort(uint256 size, uint256 notional) external {
        _state().vault.openShort(size, notional);
    }

    function closeShort(uint256 size, uint256 notional) external {
        _state().vault.closeShort(size, notional);
    }

    function recordBook() external {
        _recordBook();
    }

    function applyFunding(uint64 hour, int256 funding) external {
        ReportBooks.fund(_state(), hour, funding, _effectiveSupply());
        _recordBook();
    }

    function chargeCost(uint256 commandId, int256 cost) external {
        _chargeCost(commandId, cost);
    }

    function sendCommand(bytes calldata data) external {
        _sendCommand(data);
    }

    function trySendCommand(bytes calldata data) external returns (bool) {
        return _trySendCommand(data);
    }

    function setBaseStatus(Status status_) external {
        _state().baseStatus = status_;
    }

    /// @dev A fee in the vault and at Lighter, with a ticket for the part at Lighter.
    function forceFee(uint256 cash, uint256 receivable) external returns (uint256 ticketId) {
        _state().feeCash = cash;
        _state().feeReceivable = receivable;
        ticketId = _openTicket(WithdrawalPurpose.FeeWithdrawal, 1, receivable);
        _state().feeTickets.ids.push(ticketId);
    }

    /// @dev One more ticket of the protocol fee at Lighter, without a request.
    function addFeeTicket(uint256 amount) external {
        _state().feeReceivable += amount;
        _state().feeTickets.ids.push(_openTicket(WithdrawalPurpose.FeeWithdrawal, 1, amount));
    }

    /// @dev The ticket of a series payment, without a request.
    function openSeriesTicket(uint256 amount) external {
        _state().seriesTicket = _openTicket(WithdrawalPurpose.SeriesPayment, 1, amount);
    }

    /// @dev A ticket of the vault itself, without a request to Lighter.
    function openCapitalTicket(uint256 amount) external returns (uint256 ticketId) {
        ticketId = _openTicket(WithdrawalPurpose.Capital, 0, amount);
        _state().ownTickets.ids.push(ticketId);
        _state().capitalOpen += amount;
    }

    function askForQueue(WithdrawalPurpose purpose, uint64 roundHour, uint256 amount) external {
        _askForQueue(purpose, roundHour, amount);
    }

    function tickets() external view returns (uint256) {
        return _state().tickets;
    }

    function seriesTicket() external view returns (uint256) {
        return _state().seriesTicket;
    }

    function sweepsOpen() external view returns (uint256) {
        return _state().sweepsOpen;
    }

    /// @dev As a report at the time of the last one would.
    function setWithdrawalsExecuted(uint256 amount) external {
        _state().withdrawalsExecuted = amount;
        uint64 time = _state().reportTime;
        _state().withdrawalsExecutedAt.push(uint48(time), TicketMath.reportPoint(time, amount));
    }

    /// @dev What an accepted report stores for withdrawals, without the rest of the report.
    function recordReport(uint64 time, uint256 withdrawalsExecuted) external {
        _state().reportTime = time;
        _state().withdrawalsExecuted = withdrawalsExecuted;
        _state()
            .withdrawalsExecutedAt
            .push(uint48(time), TicketMath.reportPoint(time, withdrawalsExecuted));
    }

    function withdrawalsExecutedAt(uint64 time) external view returns (uint256) {
        return _state().withdrawalsExecutedAt.upperLookupRecent(uint48(time)) >> 48;
    }

    function reportTime() external view returns (uint64) {
        return _state().reportTime;
    }

    function forceCodec(address codec_) external {
        _state().codec = codec_;
    }
}
