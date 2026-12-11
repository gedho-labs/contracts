// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {EntryChoice, EntryPayout, Round} from "../../src/types/GedhoTypes.sol";
import {QueueAddresses} from "../../src/types/QueueState.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInOracle} from "../series/SeriesHarness.sol";
import {VaultEntrySetup} from "../vault/VaultEntrySetup.sol";
import {QueueHarness, StandInSeriesInfo} from "./QueueHarness.sol";

/// @notice The queue with the vault of VaultEntrySetup. The hour is reported, and it is minute 10.
abstract contract QueueSetup is VaultEntrySetup {
    QueueHarness internal q;
    StandInOracle internal oracle;
    StandInSeriesInfo internal seriesInfo;
    address internal alice = makeAddr("gedho.alice");
    address internal bob = makeAddr("gedho.bob");

    function setUp() public virtual override {
        super.setUp();
        oracle.setLastHour(HOUR);
    }

    function _queueAddress(VaultAddresses memory) internal override returns (address) {
        return _nextAfterVault();
    }

    function _addresses() internal override returns (VaultAddresses memory a) {
        oracle = new StandInOracle();
        seriesInfo = new StandInSeriesInfo();
        a = super._addresses();
        a.oracle = address(oracle);
        a.series = address(seriesInfo);
    }

    function _deploy() internal override {
        super._deploy();
        (address swapRouter, address poolFactory) = _queueUniswap();
        QueueHarness implementation = new QueueHarness(
            QueueAddresses(
                market,
                control,
                vault,
                IGedhoSeries(address(seriesInfo)),
                IReportOracle(address(oracle)),
                IZkLighter(address(lighter)),
                swapRouter,
                poolFactory
            )
        );
        bytes memory data = abi.encodeCall(IGedhoQueue.initialize, ());
        q = QueueHarness(_behindProxy(address(implementation), data));
        assertEq(address(q), queue);
    }

    /// @dev The router and the factory where the queue sells Yield.
    function _queueUniswap() internal virtual returns (address swapRouter, address poolFactory) {
        return (address(router), router.factory());
    }

    function _shares() internal pure returns (EntryChoice memory c) {
        c.payout = EntryPayout.Shares;
    }

    function _request(address owner, uint256 usdgAmount, uint256 assetAmount)
        internal
        returns (uint256)
    {
        return _request(owner, usdgAmount, assetAmount, _shares());
    }

    function _request(
        address owner,
        uint256 usdgAmount,
        uint256 assetAmount,
        EntryChoice memory choice
    ) internal returns (uint256) {
        usdg.mint(owner, usdgAmount);
        asset.mint(owner, assetAmount);
        vm.startPrank(owner);
        usdg.approve(address(q), usdgAmount);
        asset.approve(address(q), assetAmount);
        uint256 id = q.requestEntry(usdgAmount, assetAmount, owner, choice);
        vm.stopPrank();
        return id;
    }

    /// @dev To minute 10 of the next hour, with its report.
    function _nextHour() internal {
        uint64 hour = uint64(block.timestamp - block.timestamp % 1 hours + 1 hours);
        vm.warp(hour + 10 minutes);
        oracle.setLastHour(hour);
    }

    /// @dev Requests of now go into the round of the next hour, which takes them.
    function _closeNextRound() internal returns (uint64 hour) {
        _nextHour();
        hour = uint64(block.timestamp - 10 minutes);
        q.closeRound();
    }

    /// @dev The next round, with half of its short filled, final.
    function _finalRound() internal returns (Round memory) {
        uint64 hour = _closeNextRound();
        _execute(_allFilled() / 2, PRICE, PRICE);
        q.finalizeRound();
        return q.round(hour);
    }
}
