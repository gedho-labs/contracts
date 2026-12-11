// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Batch, Round, RoundPhase, Series, Status} from "../types/GedhoTypes.sol";
import {QueueChoices} from "./QueueChoices.sol";

/// @notice The hourly round: it takes the waiting batches and finalizes them.
abstract contract QueueRounds is QueueChoices {
    using StatusRules for Status;
    using SafeERC20 for IERC20;

    function closeRound() external override whenNotPaused nonReentrant {
        uint64 hour = _hour();
        if (_q().openRound != 0) revert RoundExecuting(_q().openRound);
        if (_q().round[hour].phase != RoundPhase.None) revert RoundNotReady(hour);
        uint256 time = block.timestamp - hour;
        if (time < P.ROUND_CLOSE_START || time > P.ROUND_CLOSE_END) revert RoundNotReady(hour);
        if (ORACLE.lastHour() < hour) revert RoundNotReady(hour);
        if (LIGHTER.desertMode()) revert LighterStopped();
        if (VAULT.openCommands().length != 0 || _seriesDue()) revert RoundNotReady(hour);
        Status current = VAULT.status();
        current.requireNormalOrNoShort();

        _roll(_q().entryBatches);
        _roll(_q().exitBatches);
        Round storage r = _q().round[hour];
        bool taken = current == Status.Normal && _takeEntries(hour, r);
        if (_takeExits(hour, r)) taken = true;
        if (!taken) revert RoundNotReady(hour);

        r.phase = RoundPhase.Executing;
        r.hour = hour;
        r.sharePrice = VAULT.sharePrice();
        r.assetPrice = VAULT.assetPrice();
        _q().openRound = hour;
        emit RoundClosed(
            hour,
            r.entryUsdg,
            r.entryAsset,
            r.entryPrice,
            r.entryValue,
            r.exitShares,
            r.sharePrice,
            r.assetPrice
        );
    }

    function finalizeRound() external override nonReentrant {
        uint64 hour = _q().openRound;
        if (hour == 0) revert NoOpenRound();
        Round storage r = _q().round[hour];
        if (r.entryBatch != 0) _finalizeEntries(hour, r);
        _finalizeExits(hour, r);

        r.phase = RoundPhase.Finalized;
        _q().openRound = 0;
        emit RoundFinalized(
            hour,
            r.sharesMinted,
            r.refundUsdg,
            r.refundAsset,
            r.exitSharesReturned,
            r.carryBatch,
            r.exitUsdg
        );
    }

    function fundRound(uint64 hour, uint256 exitUsdg, uint256 refundUsdg)
        external
        override
        onlyVault
        nonReentrant
    {
        Round storage r = _q().round[hour];
        r.exitUsdgFunded += exitUsdg;
        r.refundUsdgFunded += refundUsdg;
        emit RoundFunded(hour, exitUsdg, refundUsdg);
    }

    /// @dev The vault already took back what the round held. Entries get their part as after a final
    /// round, and the owners of exits cancel them.
    function abortRound(
        uint256 sharesMinted,
        uint256 refundUsdg,
        uint256 refundAsset,
        uint256 exitSharesReturned
    ) external override onlyVault nonReentrant {
        uint64 hour = _q().openRound;
        if (hour == 0) revert NoOpenRound();
        Round storage r = _q().round[hour];
        r.phase = RoundPhase.Aborted;
        r.sharesMinted = sharesMinted;
        r.refundUsdg = refundUsdg;
        r.refundAsset = refundAsset;
        r.exitSharesReturned = exitSharesReturned;
        if (r.entryBatch != 0) _q().waitingValue -= _q().batch[r.entryBatch].value;
        _q().openRound = 0;
        emit RoundAborted(hour, sharesMinted, refundUsdg, refundAsset, exitSharesReturned);
    }

    /// @dev Takes the waiting entries, unless the vault cannot take them now. Then they wait.
    function _takeEntries(uint64 hour, Round storage r) private returns (bool) {
        uint256 batchId = _q().entryBatches.waiting;
        Batch storage b = _q().batch[batchId];
        if (batchId == 0 || b.value == 0) return false;
        USDG.forceApprove(address(VAULT), b.usdg);
        ASSET.forceApprove(address(VAULT), b.asset);
        (uint256 commandId, uint256 value, uint256 price) = VAULT.beginEntry(hour, b.usdg, b.asset);
        USDG.forceApprove(address(VAULT), 0);
        ASSET.forceApprove(address(VAULT), 0);
        if (commandId == 0) return false;

        _q().entryBatches.waiting = 0;
        b.roundHour = hour;
        r.entryBatch = batchId;
        r.entryCommandId = commandId;
        r.entryUsdg = b.usdg;
        r.entryAsset = b.asset;
        r.entryPrice = price;
        // The parts of the requests never add up to more than the whole.
        r.entryValue =
            Math.max(value, b.usdg + Math.mulDiv(b.asset, price, VALUE_SCALE, Math.Rounding.Ceil));
        emit BatchTaken(batchId, hour);
        return true;
    }

    /// @dev Counts the USDG of the refund that came at once. The rest comes with fundRound().
    function _finalizeEntries(uint64 hour, Round storage r) private {
        uint256 before = USDG.balanceOf(address(this));
        (r.sharesMinted, r.refundUsdg, r.refundAsset) = VAULT.finalizeEntry(hour);
        r.refundUsdgFunded += USDG.balanceOf(address(this)) - before;
        _q().waitingValue -= _q().batch[r.entryBatch].value;
    }

    /// @dev A series that ended is settled before the position changes.
    function _seriesDue() private view returns (bool) {
        uint256 seriesId = SERIES.currentSeries();
        if (seriesId == 0) return false;
        Series memory s = SERIES.seriesInfo(seriesId);
        return !s.settled && block.timestamp >= s.maturity;
    }

    /// @dev Takes the waiting exits.
    function _takeExits(uint64 hour, Round storage r) internal virtual returns (bool taken);

    function _finalizeExits(uint64 hour, Round storage r) internal virtual;
}
