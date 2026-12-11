// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoAccess} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {SeriesHarness, StandInOracle, StandInQueue} from "../series/SeriesHarness.sol";
import {SeriesSetup} from "../series/SeriesSetup.sol";
import {IVaultHarness} from "../vault/VaultHarness.sol";

/// @notice The contracts of two markets beside each other, with the same Lighter, USDG and people.
contract TwoMarketsTest is SeriesSetup {
    struct Deployment {
        GedhoMarket market;
        MockCodec codec;
        IVaultHarness vault;
        SeriesHarness series;
        StandInQueue queue;
        StandInOracle oracle;
        uint48 account;
        uint16 lighterMarket;
    }

    Deployment internal eth;
    Deployment internal tst;

    function setUp() public override {
        super.setUp();
        eth = _current();
        isTest8 = true;
        _deploy();
        tst = _current();
    }

    function _current() private view returns (Deployment memory) {
        return Deployment(
            market, codec, vault, series, queue, oracle, vault.lighterAccount(), terms.lighterMarket
        );
    }

    /// @dev From now on the helpers work with this market.
    function _use(Deployment memory d) private {
        (market, codec, vault, series) = (d.market, d.codec, d.vault, d.series);
        (queue, oracle) = (d.queue, d.oracle);
        terms = d.market.terms();
        asset = MockToken(terms.asset);
        feed = MockOracle(terms.priceFeed);
    }

    /// @dev Everything of a market that another one could touch.
    function _snapshot(Deployment memory d) private view returns (bytes32) {
        return keccak256(abi.encode(_books(d), _money(d), _series(d)));
    }

    function _books(Deployment memory d) private view returns (bytes memory) {
        (Book memory entry, Book memory leaving) = d.vault.roundBooks();
        return abi.encode(
            d.vault.book(),
            entry,
            leaving,
            d.vault.nav(),
            d.vault.fundingIndex(),
            d.vault.status(),
            d.vault.readyForSeries(),
            d.vault.tickets(),
            d.vault.ticket(1),
            d.vault.sweepsOpen()
        );
    }

    function _money(Deployment memory d) private view returns (bytes memory) {
        return abi.encode(
            d.vault.totalSent(),
            d.vault.totalReceived(),
            usdg.balanceOf(address(d.vault)),
            usdg.balanceOf(address(d.series)),
            MockToken(d.market.terms().asset).balanceOf(address(d.vault)),
            lighter.account(d.account),
            lighter.getPendingBalance(address(d.vault), P.LIGHTER_ASSET_USDG)
        );
    }

    function _series(Deployment memory d) private view returns (bytes memory) {
        Series memory s = d.series.seriesInfo(d.series.currentSeries());
        bytes memory tokens;
        if (s.fix.code.length != 0 && s.yield.code.length != 0) {
            tokens = abi.encode(
                ISeriesToken(s.fix).totalSupply(),
                ISeriesToken(s.yield).totalSupply(),
                ISeriesToken(s.fix).balanceOf(alice),
                ISeriesToken(s.yield).balanceOf(alice)
            );
        }
        return abi.encode(
            s,
            tokens,
            d.vault.totalSupply(),
            d.vault.balanceOf(alice),
            d.vault.balanceOf(address(d.series))
        );
    }

    /// @dev A position that loses when the price falls, a series with packs, and money on its way.
    function _fill(Deployment memory d) private {
        _use(d);
        Book memory b = vault.book();
        b.asset = 3 * 10 ** asset.decimals();
        b.shortSize = 2 * 10 ** asset.decimals();
        b.shortNotional = 3200e6;
        b.boxReceivable = 5e6;
        vault.setBook(b);
        asset.mint(address(vault), b.asset);
        _open();
        _split(alice, 100e18);
        vault.sweepFunding();
    }

    /// @dev The snapshot sees what happens to its own market.
    /// @dev One pause stops every market.
    function test_onePauseStopsBothMarkets() public {
        vm.prank(guardian);
        control.pause();
        Deployment[2] memory both = [eth, tst];
        for (uint256 i; i < both.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(IGedhoAccess.Paused.selector);
            both[i].series.split(1e18, alice);
            vm.prank(alice);
            vm.expectRevert(IGedhoAccess.Paused.selector);
            both[i].vault.transfer(bob, 1);
        }
    }

    function test_snapshotSeesItsOwnMarket() public {
        _fill(eth);
        bytes32 before = _snapshot(eth);
        _setPrice(150_000);
        assertNotEq(_snapshot(eth), before, "price");
        _setPrice(START_PRICE);
        assertEq(_snapshot(eth), before);
        _split(alice, 1);
        assertNotEq(_snapshot(eth), before, "packs");
    }

    /// @dev Each value in it counts, also when it alone changes.
    function test_snapshotSeesEveryValue() public {
        _fill(eth);
        address v = address(vault);
        _sees(v, abi.encodeCall(vault.book, ()));
        _sees(v, abi.encodeCall(vault.roundBooks, ()));
        _sees(v, abi.encodeCall(vault.nav, ()));
        _sees(v, abi.encodeCall(vault.fundingIndex, ()));
        _sees(v, abi.encodeCall(vault.status, ()));
        _sees(v, abi.encodeCall(vault.readyForSeries, ()));
        _sees(v, abi.encodeCall(vault.tickets, ()));
        _sees(v, abi.encodeCall(vault.ticket, (1)));
        _sees(v, abi.encodeCall(vault.sweepsOpen, ()));
        _sees(v, abi.encodeCall(vault.totalSent, ()));
        _sees(v, abi.encodeCall(vault.totalReceived, ()));
        _sees(v, abi.encodeCall(vault.totalSupply, ()));
        _sees(v, abi.encodeCall(vault.balanceOf, (alice)));
        _sees(v, abi.encodeCall(vault.balanceOf, (address(series))));
        _sees(address(usdg), abi.encodeCall(usdg.balanceOf, (v)));
        _sees(address(usdg), abi.encodeCall(usdg.balanceOf, (address(series))));
        _sees(address(asset), abi.encodeCall(asset.balanceOf, (v)));
        _sees(address(lighter), abi.encodeCall(lighter.account, (eth.account)));
        _sees(
            address(lighter), abi.encodeCall(lighter.getPendingBalance, (v, P.LIGHTER_ASSET_USDG))
        );
        _sees(address(series), abi.encodeCall(series.currentSeries, ()));
        _sees(address(series), abi.encodeCall(series.seriesInfo, (1)));
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        _sees(address(fix), abi.encodeCall(fix.totalSupply, ()));
        _sees(address(fix), abi.encodeCall(fix.balanceOf, (alice)));
        _sees(address(yield), abi.encodeCall(yield.totalSupply, ()));
        _sees(address(yield), abi.encodeCall(yield.balanceOf, (alice)));
    }

    /// @dev Changes the lowest bit of the first and of the last word that the call returns.
    function _sees(address target, bytes memory call_) private {
        bytes32 before = _snapshot(eth);
        (bool ok, bytes memory data) = target.staticcall(call_);
        assertTrue(ok);
        uint256[2] memory places = [uint256(31), data.length - 1];
        for (uint256 i; i < 2; ++i) {
            data[places[i]] ^= 0x01;
            vm.mockCall(target, call_, data);
            assertNotEq(_snapshot(eth), before);
            vm.clearMockedCalls();
            data[places[i]] ^= 0x01;
        }
        assertEq(_snapshot(eth), before);
    }

    // ---------------------------------------------------------------- names and units

    function test_namesOfBothMarkets() public {
        eth.series.openSeries();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        tst.oracle.setLastHour(HOUR + 1 hours);
        tst.series.openSeries();
        string[2] memory labels = ["ETH", "TST"];
        Deployment[2] memory all = [eth, tst];
        for (uint256 i; i < 2; ++i) {
            Series memory s = all[i].series.seriesInfo(1);
            assertEq(all[i].vault.symbol(), string.concat("gFV-", labels[i]));
            assertEq(ISeriesToken(s.fix).symbol(), string.concat("gFIX-", labels[i], "-17DEC2026"));
            assertEq(
                ISeriesToken(s.yield).symbol(), string.concat("gYIELD-", labels[i], "-17DEC2026")
            );
        }
    }

    function test_decimalsOfBothMarkets() public {
        Deployment[2] memory all = [eth, tst];
        uint256[2] memory one = [uint256(1e18), 1e8];
        for (uint256 i; i < 2; ++i) {
            Book memory b = all[i].vault.book();
            int256 before = all[i].vault.nav();
            b.asset += one[i];
            all[i].vault.setBook(b);
            assertEq(all[i].vault.nav(), before + 1600e6);
        }
    }

    // ---------------------------------------------------------------- isolation

    function test_accountsAreSeparate() public view {
        assertNotEq(eth.account, tst.account);
        assertNotEq(address(eth.vault), address(tst.vault));
        assertNotEq(address(eth.series), address(tst.series));
    }

    function test_heldMarketDoesNotHoldTheOther() public {
        _runWhile(Status.Held);
    }

    function test_emergencyOfOneMarket() public {
        _runWhile(Status.Emergency);
    }

    function test_windDownOfOneMarket() public {
        _runWhile(Status.WindDown);
    }

    /// @dev A series of the second market from its start to its end, while the first one is stopped.
    function _runWhile(Status status) private {
        _fill(eth);
        if (status == Status.Held) eth.vault.setHeld(true);
        else eth.vault.setBaseStatus(status);
        assertEq(uint8(eth.vault.status()), uint8(status));
        bytes32 before = _snapshot(eth);

        _use(tst);
        _openAt(1e18);
        _split(alice, 5000e18);
        _merge(alice, 1000e18);
        _setMoney(10_000e6, 40e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        series.settle();
        vm.startPrank(alice);
        series.redeemYield(1, 4000e18, alice);
        series.redeemFix(1, 4000e18, alice);
        vm.stopPrank();
        assertTrue(series.seriesInfo(1).settled);
        assertEq(uint8(tst.vault.status()), uint8(Status.Normal));
        assertEq(_snapshot(eth), before);
    }

    /// @dev The price, the funding and a liquidation of ETH at Lighter.
    function test_lossOfOnePosition() public {
        _fill(tst);
        // Both 8 USD short with 6 USD.
        lighter.trade(eth.account, true, 50, START_PRICE);
        lighter.trade(tst.account, true, 50, START_PRICE);
        bytes32 before = _snapshot(tst);
        _use(eth);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        lighter.settleFunding(eth.lighterMarket, -1e8);
        _setPrice(300_000);
        assertTrue(lighter.liquidatable(eth.account));
        lighter.liquidate(eth.account, 50, 300_000);
        eth.vault.setBaseStatus(Status.NoShort);
        assertEq(_snapshot(tst), before);
        assertEq(lighter.value(tst.account), 6e6);
        assertEq(lighter.freeCollateral(tst.account), 2e6);
    }

    /// @dev Each vault takes only what Lighter paid for it, also when both arrive together.
    function test_withdrawalsThatArriveTogether() public {
        lighter.withdrawWithKey(eth.account, 2e6);
        lighter.withdrawWithKey(tst.account, 3e6);
        eth.vault.setWithdrawalsExecuted(2e6);
        tst.vault.setWithdrawalsExecuted(3e6);
        lighter.finishWithdrawals(address(eth.vault));
        lighter.finishWithdrawals(address(tst.vault));
        uint256 ethCash = usdg.balanceOf(address(eth.vault));
        uint256 tstCash = usdg.balanceOf(address(tst.vault));
        _noBook(eth.vault, ethCash);
        _noBook(tst.vault, tstCash);

        vm.prank(stranger);
        assertEq(eth.vault.collect(), 2e6);
        assertEq(usdg.balanceOf(address(eth.vault)), ethCash + 2e6);
        assertEq(usdg.balanceOf(address(tst.vault)), tstCash);
        assertEq(lighter.getPendingBalance(address(tst.vault), P.LIGHTER_ASSET_USDG), 3e6);
        assertEq(tst.vault.collect(), 3e6);
        assertEq(usdg.balanceOf(address(tst.vault)), tstCash + 3e6);
        assertEq(eth.vault.totalReceived(), 2e6);
        assertEq(tst.vault.totalReceived(), 3e6);
    }

    /// @dev All USDG in the vault is capital of its book.
    function _noBook(IVaultHarness v, uint256 cash) private {
        Book memory b;
        b.capitalCash = cash;
        v.setBook(b);
    }

    /// @dev A command built for one market does nothing in the account of the other.
    function test_orderOfTheOtherMarket() public {
        lighter.trade(eth.account, true, 50, START_PRICE);
        bytes memory data = tst.codec.closeShort(eth.account, 0, 2000e8);
        eth.vault.sendCommand(data);
        lighter.processAll();
        assertEq(lighter.account(eth.account).position, -50);
        eth.vault.sendCommand(eth.codec.closeShort(eth.account, 0, 2000e8));
        lighter.processAll();
        assertEq(lighter.account(eth.account).position, 0);
    }

    // ---------------------------------------------------------------- tokens and schedules

    function test_sharesOfTestInEth() public {
        _refusesShares(eth, tst);
    }

    function test_sharesOfEthInTest() public {
        _refusesShares(tst, eth);
    }

    /// @dev Shares of one market cannot be split in the other, also when every approval is given.
    function _refusesShares(Deployment memory d, Deployment memory other) private {
        _use(d);
        _openAt(1e18);
        vm.prank(alice);
        other.vault.transfer(bob, 100e18);
        vm.startPrank(bob);
        d.vault.approve(address(d.series), type(uint256).max);
        other.vault.approve(address(d.series), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1e18)
        );
        d.series.split(1e18, bob);
        vm.stopPrank();
        assertEq(other.vault.balanceOf(bob), 100e18);
    }

    function test_tokensOfTestInEth() public {
        _refusesTokens(eth, tst);
    }

    function test_tokensOfEthInTest() public {
        _refusesTokens(tst, eth);
    }

    /// @dev bob holds Fix and Yield of the other market only. They are worth nothing in this one, before
    /// and after the settlement.
    function _refusesTokens(Deployment memory d, Deployment memory other) private {
        _use(d);
        _openAt(1e18);
        _split(alice, 1000e18);
        _use(other);
        _openAt(1e18);
        _split(alice, 1000e18);
        Series memory s = other.series.seriesInfo(1);
        vm.startPrank(alice);
        ISeriesToken(s.fix).transfer(bob, 500e18);
        ISeriesToken(s.yield).transfer(bob, 500e18);
        vm.stopPrank();
        bytes memory nothing =
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1e18);

        vm.prank(bob);
        vm.expectRevert(nothing);
        d.series.merge(1e18, bob);

        _use(d);
        _setMoney(10_000e6, 40e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        series.settle();
        vm.startPrank(bob);
        vm.expectRevert(nothing);
        series.redeemFix(1, 1e18, bob);
        vm.expectRevert(nothing);
        series.redeemYield(1, 1e18, bob);
        vm.stopPrank();
        assertEq(ISeriesToken(s.fix).balanceOf(bob), 500e18);
        assertEq(ISeriesToken(s.yield).balanceOf(bob), 500e18);
        assertEq(usdg.balanceOf(bob), 0);
        assertEq(d.vault.balanceOf(bob), 0);
        assertFalse(other.series.seriesInfo(1).settled);
    }

    function test_paymentOfTheOtherVault() public {
        vm.prank(address(tst.vault));
        vm.expectRevert(IGedhoSeries.NotVault.selector);
        eth.series.fundSeries(1, 1);
        vm.prank(address(tst.series));
        vm.expectRevert(IVaultErrors.NotSeries.selector);
        eth.vault.settleSeries(1, 0);
    }

    /// @dev The second market opens its second series while the first series of ETH still runs.
    function test_schedulesAreSeparate() public {
        _use(tst);
        _openAt(1e18);
        uint64 end = series.seriesInfo(1).maturity;
        vm.warp(end - 10 days);
        uint64 hour = uint64(vm.getBlockTimestamp());
        eth.oracle.setLastHour(hour);
        tst.oracle.setLastHour(hour);
        eth.series.openSeries();
        bytes32 before = _snapshot(eth);

        _mature();
        series.settle();
        vault.setReadyForSeries(true);
        series.openSeries();
        assertEq(series.currentSeries(), 2);
        assertEq(ISeriesToken(series.seriesInfo(2).fix).symbol(), "gFIX-TST-16JAN2027");
        assertEq(_snapshot(eth), before);
        assertEq(eth.series.currentSeries(), 1);
        assertFalse(eth.series.seriesInfo(1).settled);
    }
}
