// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {GedhoAccess} from "../control/GedhoAccess.sol";
import {GedhoUpgradeable} from "../control/GedhoUpgradeable.sol";
import {MarketUpgradeable} from "../control/MarketUpgradeable.sol";
import {IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {IUniswapV3Periphery} from "../interfaces/IUniswapV3.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {Batch, EntryRequest, ExitRequest, Round} from "../types/GedhoTypes.sol";
import {LiveBatches, QueueAddresses, QueueState} from "../types/QueueState.sol";

/// @notice The addresses, the storage and the batches of the queue. It runs behind a UUPS proxy, and
/// everything it stores is in the slot of ERC-7201.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
abstract contract QueueBase is ReentrancyGuardTransient, MarketUpgradeable, IGedhoQueue {
    IGedhoVault internal immutable VAULT;
    IGedhoSeries internal immutable SERIES;
    IReportOracle internal immutable ORACLE;
    IZkLighter internal immutable LIGHTER;
    IERC20 internal immutable USDG;
    IERC20 internal immutable ASSET;
    uint256 internal immutable VALUE_SCALE;
    uint256 internal immutable MIN_DEPOSIT;
    uint256 internal immutable MAX_VALUE;
    address internal immutable SWAP_ROUTER;
    address internal immutable POOL_FACTORY;

    /// @custom:storage-location erc7201:gedho.storage.Queue
    struct QueueStorage {
        QueueState state;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("gedho.storage.Queue")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant QUEUE_STORAGE =
        0xfa0d42779302c39825216e023dda193810a4271bc8a1379c2f03017c22b84900;

    modifier onlyVault() {
        if (msg.sender != address(VAULT)) revert NotVault();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(QueueAddresses memory a) GedhoAccess(a.control) {
        VAULT = a.vault;
        SERIES = a.series;
        ORACLE = a.oracle;
        LIGHTER = a.lighter;
        USDG = IERC20(a.market.usdg());
        ASSET = IERC20(a.market.terms().asset);
        VALUE_SCALE = a.market.valueScale();
        MIN_DEPOSIT = a.market.terms().minDeposit;
        MAX_VALUE = a.market.maxValue();
        SWAP_ROUTER = a.swapRouter;
        POOL_FACTORY = a.poolFactory;
        if (IUniswapV3Periphery(SWAP_ROUTER).factory() != POOL_FACTORY) revert WrongRouter();
    }

    /// @dev Nothing to set: the proxy only marks itself as initialized.
    function initialize() external override initializer {}

    // ---------------------------------------------------------------- upgrade

    function version()
        public
        pure
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (uint256)
    {
        return 1;
    }

    function fingerprint()
        public
        view
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                CONTROL,
                VAULT,
                SERIES,
                ORACLE,
                LIGHTER,
                USDG,
                ASSET,
                VALUE_SCALE,
                MIN_DEPOSIT,
                MAX_VALUE,
                SWAP_ROUTER,
                POOL_FACTORY
            )
        );
    }

    // ---------------------------------------------------------------- views

    function openRound() external view override returns (uint64) {
        return _q().openRound;
    }

    function entryRequest(uint256 requestId) external view override returns (EntryRequest memory) {
        return _q().entries[requestId];
    }

    function exitRequest(uint256 requestId) external view override returns (ExitRequest memory) {
        return _q().exits[requestId];
    }

    function batch(uint256 batchId) external view override returns (Batch memory) {
        return _q().batch[batchId];
    }

    /// @dev A new batch of an earlier hour joins the waiting one with the next request or round.
    function liveBatches()
        external
        view
        override
        returns (uint256 newEntry, uint256 waitingEntry, uint256 newExit, uint256 waitingExit)
    {
        return (
            _q().entryBatches.fresh,
            _q().entryBatches.waiting,
            _q().exitBatches.fresh,
            _q().exitBatches.waiting
        );
    }

    function round(uint64 hour) external view override returns (Round memory) {
        return _q().round[hour];
    }

    // ---------------------------------------------------------------- batches

    function _q() internal pure returns (QueueState storage s) {
        assembly ("memory-safe") {
            s.slot := QUEUE_STORAGE
        }
    }

    function _hour() internal view returns (uint64) {
        return uint64(block.timestamp - block.timestamp % P.ROUND_LENGTH);
    }

    /// @dev The batch that holds `batchId` now.
    function _holder(uint256 batchId) internal view returns (uint256) {
        uint256 parent = _q().batch[batchId].parent;
        return parent != 0 ? parent : batchId;
    }

    /// @dev The batch for a request of this hour.
    function _newBatch(LiveBatches storage live) internal returns (uint256 batchId) {
        _roll(live);
        batchId = live.fresh;
        if (batchId != 0) return batchId;
        batchId = _createBatch();
        live.fresh = batchId;
    }

    function _createBatch() internal returns (uint256 batchId) {
        batchId = ++_q().batches;
        _q().batch[batchId].hour = _hour();
    }

    /// @dev A new batch of an earlier hour now waits for a round: alone, or inside the waiting batch.
    function _roll(LiveBatches storage live) internal {
        uint256 fresh = live.fresh;
        if (fresh == 0 || _q().batch[fresh].hour == _hour()) return;
        live.fresh = 0;
        uint256 waiting = live.waiting;
        if (waiting == 0) {
            live.waiting = fresh;
            return;
        }
        Batch storage from = _q().batch[fresh];
        Batch storage to = _q().batch[waiting];
        to.usdg += from.usdg;
        to.asset += from.asset;
        to.value += from.value;
        to.shares += from.shares;
        from.parent = waiting;
        emit BatchMerged(fresh, waiting);
    }
}
