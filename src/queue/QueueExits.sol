// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {StatusRules} from "../libraries/StatusRules.sol";
import {Batch, ExitRequest, Round, RoundPhase, Status} from "../types/GedhoTypes.sol";
import {QueueRounds} from "./QueueRounds.sol";

/// @notice FV that waits for a round to leave, and the USDG it gets.
abstract contract QueueExits is QueueRounds {
    using StatusRules for Status;
    using SafeERC20 for IERC20;

    function requestExit(uint256 shares, address owner)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 requestId)
    {
        if (owner == address(0)) revert NoOwner();
        if (shares == 0) revert ZeroAmount();
        VAULT.status().requireNotWindDown();

        uint256 batchId = _newBatch(_q().exitBatches);
        _q().batch[batchId].shares += shares;
        requestId = ++_q().requests;
        ExitRequest storage r = _q().exits[requestId];
        r.owner = owner;
        r.batch = batchId;
        r.shares = shares;
        emit ExitRequested(requestId, owner, batchId, shares);
        IERC20(address(VAULT)).safeTransferFrom(msg.sender, address(this), shares);
    }

    function cancelExit(uint256 requestId) external override whenNotPaused nonReentrant {
        ExitRequest storage r = _q().exits[requestId];
        if (r.owner == address(0) || r.cancelled) revert RequestClosed(requestId);
        if (msg.sender != r.owner) revert NotOwner(requestId);
        Batch storage b = _q().batch[_holder(r.batch)];
        // The shares of a round that a wind-down aborted came back whole.
        bool aborted = _q().round[b.roundHour].phase == RoundPhase.Aborted;
        if (b.roundHour != 0 && !aborted) revert RequestTaken(requestId);

        r.cancelled = true;
        if (!aborted) b.shares -= r.shares;
        emit ExitCancelled(requestId, r.owner, r.shares);
        IERC20(address(VAULT)).safeTransfer(r.owner, r.shares);
    }

    function claimExit(uint256 requestId)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 usdg)
    {
        ExitRequest storage r = _q().exits[requestId];
        if (r.owner == address(0) || r.cancelled) revert RequestClosed(requestId);
        Round storage rd = _exitRound(r.batch);
        if (rd.phase != RoundPhase.Finalized) revert NothingToClaim(requestId);
        uint256 usdgDue;
        (usdg, usdgDue) = _payout(r, rd);
        if (usdg == 0) {
            if (r.usdgPaid == usdgDue) revert RequestClosed(requestId);
            revert NothingToClaim(requestId);
        }

        r.usdgPaid += usdg;
        emit ExitClaimed(requestId, r.owner, usdg);
        USDG.safeTransfer(r.owner, usdg);
    }

    function carryExit(uint256 requestId)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 nextRequestId)
    {
        ExitRequest storage r = _q().exits[requestId];
        if (r.owner == address(0) || r.cancelled || r.next != 0) revert RequestClosed(requestId);
        Round storage rd = _exitRound(r.batch);
        uint256 shares = _returned(r, rd);
        if (shares == 0) revert NothingToClaim(requestId);

        nextRequestId = ++_q().requests;
        r.next = nextRequestId;
        ExitRequest storage n = _q().exits[nextRequestId];
        n.owner = r.owner;
        n.batch = rd.carryBatch;
        n.shares = shares;
        emit ExitCarried(requestId, nextRequestId, shares);
    }

    function previewExit(uint256 requestId)
        external
        view
        override
        returns (uint256 usdg, uint256 usdgWaiting, uint256 sharesWaiting)
    {
        ExitRequest storage r = _q().exits[requestId];
        if (r.owner == address(0) || r.cancelled) return (0, 0, 0);
        Round storage rd = _exitRound(r.batch);
        if (rd.phase != RoundPhase.Finalized) return (0, 0, r.shares);
        uint256 usdgDue;
        (usdg, usdgDue) = _payout(r, rd);
        usdgWaiting = usdgDue - r.usdgPaid - usdg;
        if (r.next == 0) sharesWaiting = _returned(r, rd);
    }

    /// @dev Takes the waiting exits, unless their short is below one lot. Then they wait.
    function _takeExits(uint64 hour, Round storage r) internal override returns (bool) {
        uint256 batchId = _q().exitBatches.waiting;
        Batch storage b = _q().batch[batchId];
        if (batchId == 0 || b.shares == 0) return false;
        uint256 commandId = VAULT.beginExit(hour, b.shares);
        if (commandId == 0) return false;

        _q().exitBatches.waiting = 0;
        b.roundHour = hour;
        r.exitBatch = batchId;
        r.exitCommandId = commandId;
        r.exitShares = b.shares;
        emit BatchTaken(batchId, hour);
        return true;
    }

    /// @dev Counts the USDG that came at once. The rest comes with fundRound(). Shares that come back
    /// wait for the next round in the waiting batch.
    function _finalizeExits(uint64 hour, Round storage r) internal override {
        if (r.exitBatch == 0) return;
        uint256 before = USDG.balanceOf(address(this));
        (r.exitSharesReturned, r.exitUsdg) = VAULT.finalizeExit(hour);
        r.exitUsdgFunded += USDG.balanceOf(address(this)) - before;
        if (r.exitSharesReturned == 0) return;

        _roll(_q().exitBatches);
        uint256 batchId = _q().exitBatches.waiting;
        if (batchId == 0) {
            batchId = _createBatch();
            _q().exitBatches.waiting = batchId;
        }
        _q().batch[batchId].shares += r.exitSharesReturned;
        r.carryBatch = batchId;
    }

    /// @dev The round that took the batch of a request. Empty while none did.
    function _exitRound(uint256 batchId) private view returns (Round storage) {
        return _q().round[_q().batch[_holder(batchId)].roundHour];
    }

    /// @dev USDG that arrived and is not paid yet, and all USDG of the request. Both round down.
    function _payout(ExitRequest storage r, Round storage rd)
        private
        view
        returns (uint256 usdg, uint256 usdgDue)
    {
        usdg = Math.mulDiv(rd.exitUsdgFunded, r.shares, rd.exitShares) - r.usdgPaid;
        usdgDue = Math.mulDiv(rd.exitUsdg, r.shares, rd.exitShares);
    }

    /// @dev Part of the shares that came back, rounded down. Zero before the final.
    function _returned(ExitRequest storage r, Round storage rd) private view returns (uint256) {
        if (rd.phase != RoundPhase.Finalized) return 0;
        return Math.mulDiv(rd.exitSharesReturned, r.shares, rd.exitShares);
    }
}
