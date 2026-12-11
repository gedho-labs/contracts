// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {
    Batch,
    EntryChoice,
    EntryPayout,
    EntryRequest,
    Round,
    RoundPhase,
    Status
} from "../types/GedhoTypes.sol";
import {QueueBase} from "./QueueBase.sol";

/// @notice Deposits that wait for a round, and what they get from it.
abstract contract QueueEntries is QueueBase {
    using SafeERC20 for IERC20;

    function requestEntry(uint256 usdg, uint256 asset, address owner, EntryChoice calldata choice)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 requestId)
    {
        if (owner == address(0)) revert NoOwner();
        if (usdg == 0 && asset == 0) revert ZeroAmount();
        if (choice.payout == EntryPayout.FixAndUsdg && choice.minYieldPrice == 0) {
            revert BadChoice();
        }
        Status current = VAULT.status();
        if (current != Status.Normal) {
            if (current != Status.Held || VAULT.baseStatus() != Status.Normal) {
                revert StatusForbids(current);
            }
        }

        (uint256 usdgIn, uint256 assetIn) = _receive(usdg, asset);
        uint256 value = usdgIn;
        if (assetIn != 0) value += Math.mulDiv(assetIn, VAULT.assetPrice(), VALUE_SCALE);
        if (value < MIN_DEPOSIT) revert BelowMinimum(value, MIN_DEPOSIT);
        uint256 room = _room();
        if (value > room) revert VaultFull(room);

        uint256 batchId = _newBatch(_q().entryBatches);
        Batch storage b = _q().batch[batchId];
        b.usdg += usdgIn;
        b.asset += assetIn;
        b.value += value;
        _q().waitingValue += value;
        requestId = ++_q().requests;
        EntryRequest storage r = _q().entries[requestId];
        r.owner = owner;
        r.batch = batchId;
        r.usdg = usdgIn;
        r.asset = assetIn;
        r.value = value;
        r.choice = choice;
        emit EntryRequested(requestId, owner, batchId, usdgIn, assetIn, choice);
    }

    function cancelEntry(uint256 requestId) external override whenNotPaused nonReentrant {
        EntryRequest storage r = _q().entries[requestId];
        if (r.owner == address(0) || r.cancelled) revert RequestClosed(requestId);
        if (msg.sender != r.owner) revert NotOwner(requestId);
        Batch storage b = _q().batch[_holder(r.batch)];
        if (b.roundHour != 0) revert RequestTaken(requestId);

        r.cancelled = true;
        b.usdg -= r.usdg;
        b.asset -= r.asset;
        b.value -= r.value;
        _q().waitingValue -= r.value;
        emit EntryCancelled(requestId, r.owner);
        if (r.usdg != 0) USDG.safeTransfer(r.owner, r.usdg);
        if (r.asset != 0) ASSET.safeTransfer(r.owner, r.asset);
    }

    function claimEntry(uint256 requestId)
        external
        override
        whenNotPaused
        nonReentrant
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset)
    {
        EntryRequest storage r = _q().entries[requestId];
        if (r.owner == address(0) || r.cancelled) revert RequestClosed(requestId);
        Round storage rd = _finalRound(r.batch);
        if (!_ended(rd)) revert NothingToClaim(requestId);
        bool takesShares = r.choice.payout == EntryPayout.Shares || msg.sender == r.owner;
        uint256 usdgDue;
        (shares, refundAsset, refundUsdg, usdgDue) = _parts(r, rd);
        if (!takesShares) shares = 0;
        if (shares == 0 && refundAsset == 0 && refundUsdg == 0) {
            if (r.sharesPaid && r.assetPaid && r.usdgPaid == usdgDue) {
                revert RequestClosed(requestId);
            }
            revert NothingToClaim(requestId);
        }

        if (takesShares) r.sharesPaid = true;
        r.assetPaid = true;
        r.usdgPaid += refundUsdg;
        emit EntryClaimed(requestId, r.owner, shares, refundUsdg, refundAsset);
        if (shares != 0) IERC20(address(VAULT)).safeTransfer(r.owner, shares);
        if (refundUsdg != 0) USDG.safeTransfer(r.owner, refundUsdg);
        if (refundAsset != 0) ASSET.safeTransfer(r.owner, refundAsset);
    }

    function previewEntry(uint256 requestId)
        external
        view
        override
        returns (uint256 shares, uint256 refundUsdg, uint256 refundAsset, uint256 usdgWaiting)
    {
        EntryRequest storage r = _q().entries[requestId];
        if (r.owner == address(0) || r.cancelled) return (0, 0, 0, 0);
        Round storage rd = _finalRound(r.batch);
        if (!_ended(rd)) return (0, 0, 0, 0);
        uint256 usdgDue;
        (shares, refundAsset, refundUsdg, usdgDue) = _parts(r, rd);
        usdgWaiting = usdgDue - r.usdgPaid - refundUsdg;
    }

    /// @dev A round that a wind-down aborted pays its entries like a final one.
    function _ended(Round storage rd) internal view returns (bool) {
        return rd.phase == RoundPhase.Finalized || rd.phase == RoundPhase.Aborted;
    }

    /// @dev The round that took the batch of a request. Empty while none did.
    function _finalRound(uint256 batchId) internal view returns (Round storage) {
        return _q().round[_q().batch[_holder(batchId)].roundHour];
    }

    /// @dev What is still to pay, at the price of the round, and `usdgDue`, all USDG of the request
    /// with what has not arrived. All parts round down.
    function _parts(EntryRequest storage r, Round storage rd)
        internal
        view
        returns (uint256 shares, uint256 asset, uint256 usdg, uint256 usdgDue)
    {
        uint256 part = r.usdg + Math.mulDiv(r.asset, rd.entryPrice, VALUE_SCALE);
        uint256 total = rd.entryValue;
        if (!r.sharesPaid) shares = Math.mulDiv(rd.sharesMinted, part, total);
        if (!r.assetPaid) asset = Math.mulDiv(rd.refundAsset, part, total);
        usdg = Math.mulDiv(rd.refundUsdgFunded, part, total) - r.usdgPaid;
        usdgDue = Math.mulDiv(rd.refundUsdg, part, total);
    }

    /// @dev Room below the largest value, for deposits that wait and the new one.
    function _room() private view returns (uint256) {
        int256 nav = VAULT.nav();
        uint256 used = (nav > 0 ? uint256(nav) : 0) + _q().waitingValue;
        return Math.saturatingSub(MAX_VALUE, used);
    }

    /// @dev Books what arrived, not what was asked for.
    function _receive(uint256 usdg, uint256 asset)
        private
        returns (uint256 usdgIn, uint256 assetIn)
    {
        if (usdg != 0) {
            uint256 before = USDG.balanceOf(address(this));
            USDG.safeTransferFrom(msg.sender, address(this), usdg);
            usdgIn = USDG.balanceOf(address(this)) - before;
        }
        if (asset != 0) {
            uint256 before = ASSET.balanceOf(address(this));
            ASSET.safeTransferFrom(msg.sender, address(this), asset);
            assetIn = ASSET.balanceOf(address(this)) - before;
        }
    }
}
