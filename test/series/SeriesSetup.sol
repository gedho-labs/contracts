// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultSetup} from "../vault/VaultSetup.sol";
import {SeriesHarness, StandInOracle, StandInQueue} from "./SeriesHarness.sol";

/// @notice A vault that is ready for its first series, with 10,000 FV of `alice`. One FV is worth 1 USD.
abstract contract SeriesSetup is VaultSetup {
    /// @dev 17 November 2026, 10:00 UTC.
    uint64 internal constant HOUR = 1_794_909_600;
    uint256 internal constant SHARES = 10_000e18;

    address internal alice = makeAddr("gedho.alice");
    address internal bob = makeAddr("gedho.bob");
    SeriesHarness internal series;
    address internal seriesAddress;
    StandInQueue internal queue;
    StandInOracle internal oracle;

    function _deploy() internal virtual override {
        super._deploy();
        series = _newSeries(_seriesLength());
        assertEq(address(series), seriesAddress);
        vm.warp(HOUR);
        _setPrice(START_PRICE);
        _seed();
        vault.mint(alice, SHARES);
        _setSharePrice(1e18);
        vault.setGoodPrice(1600e8);
        vault.setBaseStatus(Status.Normal);
        vault.setReadyForSeries(true);
        vm.prank(alice);
        vault.approve(address(series), type(uint256).max);
    }

    /// @dev Behind its proxy.
    function _newSeries(uint256 length) internal returns (SeriesHarness) {
        SeriesHarness implementation = new SeriesHarness(
            control,
            vault,
            IGedhoQueue(address(queue)),
            IReportOracle(address(oracle)),
            IZkLighter(address(lighter)),
            usdg,
            length
        );
        bytes memory data = abi.encodeCall(IGedhoSeries.initialize, ());
        return SeriesHarness(_behindProxy(address(implementation), data));
    }

    /// @dev Without a fee every settlement is the same as before there was one. ProtocolFee.t.sol charges
    /// it.
    constructor() {
        initialFee = 0;
    }

    function _seriesLength() internal virtual returns (uint256) {
        return 30 days;
    }

    /// @dev The vault is deployed next, and the series after it.
    function _addresses() internal virtual override returns (VaultAddresses memory a) {
        queue = new StandInQueue();
        oracle = new StandInOracle();
        oracle.setLastHour(HOUR);
        a = super._addresses();
        a.queue = address(queue);
        a.oracle = address(oracle);
        seriesAddress = _nextAfterVault();
        a.series = seriesAddress;
    }

    /// @dev All value as capital in the vault, so in steps of one USDG unit.
    function _setSharePrice(uint256 price) internal {
        Book memory b;
        b.capitalCash = price * vault.effectiveSupply() / P.SHARE_PRICE_SCALE;
        vault.setBook(b);
    }

    /// @dev The capital and the box of the vault. Of both, `atLighter` is not in the vault.
    function _setMoney(int256 capital, uint256 box, uint256 atLighter) internal {
        Book memory b;
        b.collateral = capital;
        b.boxCash = box - atLighter;
        b.boxReceivable = int256(atLighter);
        vault.setBook(b);
        deal(address(usdg), address(vault), box - atLighter);
    }

    /// @dev Time and report of the first hour in which the series can be settled.
    function _mature() internal {
        uint64 maturity = series.seriesInfo(series.currentSeries()).maturity;
        vm.warp(maturity);
        oracle.setLastHour(maturity);
    }

    function _open() internal returns (uint256 seriesId, Series memory s) {
        seriesId = series.openSeries();
        s = series.seriesInfo(seriesId);
    }

    function _tokens() internal view returns (ISeriesToken fix, ISeriesToken yield) {
        Series memory s = series.seriesInfo(series.currentSeries());
        return (ISeriesToken(s.fix), ISeriesToken(s.yield));
    }

    function _openAt(uint256 price) internal returns (Series memory s) {
        _setSharePrice(price);
        (, s) = _open();
    }

    function _split(address from, uint256 packs) internal returns (uint256 sharesLocked) {
        vm.prank(from);
        return series.split(packs, from);
    }

    function _merge(address from, uint256 packs) internal returns (uint256 sharesReturned) {
        vm.prank(from);
        return series.merge(packs, from);
    }

    /// @dev Smallest whole number that is not below sharesPerPack * packs / 1e18.
    function _roundedUp(uint256 sharesPerPack, uint256 packs) internal pure returns (uint256) {
        uint256 product = sharesPerPack * packs;
        return product / 1e18 + (product % 1e18 == 0 ? 0 : 1);
    }

    /// @dev Everything that a split, a merge or a claim must not need fails from now on.
    function _breakEverything() internal {
        vm.warp(vm.getBlockTimestamp() + 2 days);
        feed.setBroken(true);
        bytes memory reason = "broken";
        vm.mockCallRevert(address(lighter), bytes(""), reason);
        vm.mockCallRevert(address(queue), bytes(""), reason);
        vm.mockCallRevert(address(oracle), bytes(""), reason);
        vm.mockCallRevert(address(market), bytes(""), reason);
        bytes4[10] memory views = [
            vault.market.selector,
            vault.status.selector,
            vault.holdReasons.selector,
            vault.assetPrice.selector,
            vault.sharePrice.selector,
            vault.fundingIndex.selector,
            vault.nav.selector,
            vault.openCommands.selector,
            vault.readyForSeries.selector,
            vault.book.selector
        ];
        for (uint256 i; i < views.length; ++i) {
            vm.mockCallRevert(address(vault), abi.encodeWithSelector(views[i]), reason);
        }
    }
}
