// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {Book, CommandKind, HoldReason, Status, WithdrawalPurpose} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {ExtensionAdmin} from "./ExtensionAdmin.sol";

/// @notice Anyone moves money between the vault and its Lighter account.
abstract contract ExtensionMoney is ExtensionAdmin {
    using SafeCast for int256;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- deposits

    function depositCollateral() external override onlyVault nonReentrant returns (uint256 amount) {
        _requireDepositAllowed();
        Book storage b = _state().vault;
        uint256 capital = Math.saturatingSub(b.capitalCash, _reservedCapital());
        uint256 debt = b.boxReceivable < 0 ? Math.min((-b.boxReceivable).toUint256(), b.boxCash) : 0;
        uint256 entry = _freeEntryCash();
        amount = capital + debt + entry;
        if (amount < P.LIGHTER_MIN_DEPOSIT) revert NothingToDo();

        b.capitalCash -= capital;
        b.collateral += capital.toInt256();
        b.boxCash -= debt;
        b.boxReceivable += debt.toInt256();
        if (entry != 0) _moveEntryCash(entry);
        _sendToLighter(amount);
        _recordBook();
    }

    /// @dev Not in an emergency, not after emergencyExit() (its money is the sale of the asset), and
    /// without a short only for a Reopen that is open.
    function _requireDepositAllowed() internal view virtual {
        VaultState storage s = _state();
        Status base = s.baseStatus;
        if (base == Status.Emergency || base == Status.WindDown) revert StatusForbids(base);
        if (LIGHTER.desertMode()) revert LighterStopped();
        if (s.holds & HoldReason.EMERGENCY_EXIT != 0) revert StatusForbids(Status.Held);
        if (base == Status.NoShort && !_isOpen(CommandKind.Reopen)) revert StatusForbids(base);
    }

    // ---------------------------------------------------------------- withdrawals

    function sweepFunding() external override onlyVault nonReentrant returns (uint256 ticketId) {
        _requireNotWindDown();
        int256 notAsked = _state().vault.boxReceivable - _state().sweepsOpen.toInt256();
        if (notAsked < int256(P.MIN_SWEEP)) revert NothingToDo();
        uint256 amount = uint256(notAsked);
        _state().sweepsOpen += amount;
        ticketId = _openTicket(WithdrawalPurpose.FundingSweep, 0, amount);
        _state().ownTickets.ids.push(ticketId);
        _withdraw(amount);
    }

    /// @dev The main account only. Requests of other accounts are not counted, so that nobody can hold
    /// this back with small ones.
    function retryWithdrawal(uint256 amount) external override onlyVault nonReentrant {
        _requireNotWindDown();
        if (_state().seededAt == 0 || amount == 0) revert NothingToDo();
        uint256 limit = TicketMath.retryLimit(_state());
        if (amount > limit) revert AboveLimit(limit);
        emit WithdrawalRequested(0, WithdrawalPurpose.NoTicket, _state().lighterAccount, amount);
        _withdraw(amount);
    }

    // ---------------------------------------------------------------- protocol fee

    /// @dev Always to the treasury of GedhoControl. In a wind-down the fee that was not sent belongs to the
    /// owners of FV.
    function sendFee() external override onlyVault nonReentrant returns (uint256 amount) {
        _requireNotWindDown();
        amount = _state().feeCash;
        if (amount == 0) return 0;
        _state().feeCash = 0;
        address treasury = CONTROL.treasury();
        emit FeeSent(treasury, amount);
        USDG.safeTransfer(treasury, amount);
    }

    // ---------------------------------------------------------------- arrivals

    function collect() external override onlyVault nonReentrant returns (uint256) {
        return _collect();
    }

    function _collect() internal returns (uint256 amount) {
        _fetchPending();
        // Arrivals are counted from the balance, because anyone can make Lighter pay the vault.
        uint256 arrived = Math.saturatingSub(USDG.balanceOf(address(this)), _cash());
        TicketMath.Arrival memory a = TicketMath.collect(_state(), arrived, _reservedCapital());
        uint256 received = a.amount;
        amount = received + a.fromCash + a.fromCapital;
        if (amount == 0) return 0;

        if (received != 0) emit WithdrawalReceived(received, _state().totalReceived);
        _recordBook();
        if (a.toSeries != 0) _paySeries(a.seriesId, a.toSeries);
        if (a.toQueue != 0) _payQueue(a.toQueue, a.filled, a.parts);
        if (a.fromCapital != 0) _payQueue(a.fromCapital, a.filledFromCapital, a.partsFromCapital);
    }
}
