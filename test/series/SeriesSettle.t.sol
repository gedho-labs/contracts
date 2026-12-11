// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Reads the values while it is called in place of Lighter.
contract ValueReader {
    IGedhoSeries private immutable SERIES;
    uint256 public pack;
    uint256 public fix;
    uint256 public yield;

    constructor(IGedhoSeries series) {
        SERIES = series;
    }

    fallback() external {
        (pack, fix, yield) = SERIES.packValues(1);
    }
}

/// @notice 10,020 FV, 10,000 of them in packs. The index rises by 0.0040 until the end.
contract SeriesSettleTest is SeriesSetup {
    /// @dev 40 USD at 1.0040 USD for one FV, rounded up.
    uint256 internal constant BURNED = 39_840_637_450_199_203_188;
    uint256 internal constant FIX_SHARES = 10_000e18 - BURNED;

    function setUp() public override {
        super.setUp();
        _openAt(1e18);
        _split(alice, 10_000e18);
        _setMoney(10_020e6, 40.08e6, 0);
        vault.setFundingIndex(0.004e18);
        assertEq(vault.sharePrice(), 1.004e18);
        _mature();
    }

    // ---------------------------------------------------------------- result

    function test_exampleOfTenThousandPacks() public {
        vm.expectEmit(address(vault));
        emit IERC20.Transfer(address(series), address(0), BURNED);
        vm.expectEmit(address(vault));
        emit IVaultEvents.SeriesPaid(1, 40e6, BURNED);
        vm.expectEmit(address(usdg));
        emit IERC20.Transfer(address(vault), address(series), 40e6);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesFunded(1, 40e6, 40e6);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesSettled(
            1, 1.004e18, 0.004e18, 10_000e18, 1.004e18, 0.004e18, 40e6, BURNED, FIX_SHARES
        );
        vm.prank(stranger);
        series.settle();

        Series memory s = series.seriesInfo(1);
        assertTrue(s.settled);
        assertEq(s.packs, 10_000e18);
        assertEq(s.packsAtSettlement, 10_000e18);
        assertEq(s.yieldUsdg, 40e6);
        assertEq(s.yieldUsdgFunded, 40e6);
        assertEq(s.fixShares, FIX_SHARES);
        assertEq(s.lockedShares, FIX_SHARES);
        assertEq(vault.balanceOf(address(series)), FIX_SHARES);
        assertEq(usdg.balanceOf(address(series)), 40e6);
        assertEq(vault.totalSupply(), 10_020e18 - BURNED);
        assertEq(vault.sharePrice(), 1.004e18, "the price stays");
        // 9,960.159362 FV, worth 10,000 USD.
        assertEq(FIX_SHARES / 1e12, 9_960_159_362);
        assertApproxEqAbs(FIX_SHARES * 1.004e18 / 1e18, 10_000e18, 2);
    }

    /// @dev Fix and Yield are still there, and only the owners can burn them.
    function test_tokensStay() public {
        series.settle();
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.balanceOf(alice), 10_000e18);
        assertEq(yield.balanceOf(alice), 10_000e18);
    }

    function test_negativeFunding() public {
        vault.setFundingIndex(-0.003e18);
        _setMoney(9989.94e6, 0, 0);
        assertEq(vault.sharePrice(), 0.997e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesSettled(
            1, 0.997e18, -0.003e18, 10_000e18, 0.997e18, 0, 0, 0, 10_000e18
        );
        series.settle();
        assertEq(series.seriesInfo(1).fixShares, 10_000e18);
        assertEq(usdg.balanceOf(address(series)), 0);
    }

    /// @dev Yield keeps its claim, and Fix takes the loss.
    function test_vaultThatLost() public {
        _setMoney(5010e6, 40.08e6, 0);
        assertEq(vault.sharePrice(), 0.504e18);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 40e6);
        assertApproxEqAbs(s.fixShares * 0.504e18 / 1e18, 5000e18, 1e6);
        assertEq(vault.sharePrice(), 0.504e18);
    }

    /// @dev Yield never gets more than the pack. Nothing is left for Fix then.
    function test_vaultThatLostNearlyAll() public {
        _setMoney(-39.078e6, 40.08e6, 0);
        assertEq(vault.sharePrice(), 0.0001e18);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 1e6, "not 40 USD");
        assertEq(s.fixShares, 0);
        assertEq(vault.balanceOf(address(series)), 0);
    }

    function test_vaultThatIsWorthless() public {
        _setMoney(-100e6, 40.08e6, 0);
        assertEq(vault.sharePrice(), 0);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 0);
        assertEq(s.fixShares, 10_000e18);
    }

    /// @dev Cannot happen when the index and the box belong together. The box is the limit anyway.
    function test_boxWithTooLittle() public {
        _setMoney(10_030e6, 30.08e6, 0);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 30.08e6);
        assertEq(s.yieldUsdgFunded, 30.08e6);
    }

    /// @dev Cannot happen either. Nothing is paid, and the settlement goes on.
    function test_boxWithDebt() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (1e6, -2e6);
        vault.setBook(b);
        series.settle();
        assertEq(series.seriesInfo(1).yieldUsdg, 0);
        assertEq(series.seriesInfo(1).fixShares, 10_000e18);
    }

    function test_noPacks() public {
        _merge(alice, 10_000e18);
        vault.setReadyForSeries(true);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesSettled(1, 1.004e18, 0.004e18, 0, 1.004e18, 0.004e18, 0, 0, 0);
        vm.expectCall(address(vault), abi.encodeCall(vault.settleSeries, (1, 0)));
        series.settle();
        assertTrue(series.seriesInfo(1).settled);
        assertFalse(vault.readyForSeries());
    }

    /// @dev What rounding left stays there.
    function test_noPacksAndSomeRounding() public {
        series.settle();
        vault.setReadyForSeries(true);
        _setSharePrice(1.3e18);
        _open();
        vault.mint(alice, 10e18);
        _split(alice, 7);
        _merge(alice, 3);
        _merge(alice, 4);
        uint256 locked = series.seriesInfo(2).lockedShares;
        assertGt(locked, 0);
        _mature();
        series.settle();
        assertEq(series.seriesInfo(2).fixShares, locked);
        assertEq(series.seriesInfo(2).packsAtSettlement, 0);
    }

    /// @dev Not all shares are in packs.
    function test_otherOwnersKeepTheirPrice() public {
        _merge(alice, 6000e18);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 16e6);
        assertEq(vault.sharePrice(), 1.004e18);
        assertEq(vault.balanceOf(alice), 6000e18);
    }

    function test_smallestSeries() public {
        _merge(alice, 10_000e18 - 1);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 0, "less than one USDG unit");
        assertEq(s.fixShares, 1);
    }

    function test_withoutAShort() public {
        vault.setBaseStatus(Status.NoShort);
        series.settle();
        assertEq(series.seriesInfo(1).yieldUsdgFunded, 40e6);
    }

    // ---------------------------------------------------------------- Yield that is at Lighter

    function test_valuesAreFixedBeforeTheMoneyArrives() public {
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 40e6);
        assertEq(s.yieldUsdgFunded, 25e6);
        assertEq(s.fixShares, FIX_SHARES);

        vault.setFundingIndex(0.01e18);
        _setMoney(20_000e6, 0, 0);
        usdg.mint(address(vault), 6e6);
        vault.collect();
        assertEq(series.seriesInfo(1).yieldUsdgFunded, 31e6);
        usdg.mint(address(vault), 9e6);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesFunded(1, 9e6, 40e6);
        vault.collect();
        s = series.seriesInfo(1);
        assertEq(s.yieldUsdg, 40e6);
        assertEq(s.yieldUsdgFunded, 40e6);
        assertEq(s.fixShares, FIX_SHARES);
        assertEq(usdg.balanceOf(address(series)), 40e6);
    }

    /// @dev Whoever is called during the settlement sees the values from before it.
    function test_valuesDuringTheSettlement() public {
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        ValueReader reader = new ValueReader(series);
        codec.setTarget(address(reader));
        series.settle();
        assertEq(reader.pack(), 1.004e18);
        assertEq(reader.fix(), 1e18);
        assertEq(reader.yield(), 0.004e18);
    }

    function test_whenLighterRefuses() public {
        _setMoney(10_020e6, 40.08e6, 15.08e6);
        bytes4 withdraw = IZkLighter.withdraw.selector;
        vm.mockCallRevert(address(lighter), abi.encodeWithSelector(withdraw), "changed");
        series.settle();
        Series memory s = series.seriesInfo(1);
        assertEq(s.yieldUsdgFunded, 25e6);
        assertEq(s.fixShares, FIX_SHARES);
    }

    /// @dev Too little gas fails the call. It never only fails the request to Lighter.
    function test_littleGas() public {
        _setMoney(10_020e6, 40.08e6, 40.08e6);
        uint64 open = lighter.openPriorityRequestCount();
        uint256 settled;
        for (uint256 gas = 60_000; gas < 1_500_000; gas += 1000) {
            uint256 before = vm.snapshotState();
            try series.settle{gas: gas}() {
                ++settled;
                assertEq(lighter.openPriorityRequestCount(), open + 1);
            } catch {}
            vm.revertToState(before);
        }
        assertGt(settled, 0);
    }

    // ---------------------------------------------------------------- conditions

    /// @dev Everything is wrong at first, and is repaired in the order of the checks.
    function test_orderOfTheConditions() public {
        uint64 maturity = uint64(vm.getBlockTimestamp());
        vm.warp(maturity - 1);
        oracle.setLastHour(maturity - 2 hours);
        vault.setHeld(true);
        vault.setOpenCommands(new uint256[](1));
        queue.setOpenRound(HOUR);
        bytes memory noPrice = abi.encodeWithSelector(IVaultErrors.PriceStale.selector, 0);
        vm.mockCallRevert(address(vault), abi.encodeCall(vault.assetPrice, ()), noPrice);

        _refuses(abi.encodeWithSelector(IGedhoSeries.SeriesNotMatured.selector, maturity));
        vm.warp(maturity);
        _refuses(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.Held));
        vault.setHeld(false);
        _refuses(abi.encodeWithSelector(IGedhoSeries.ReportNotFresh.selector, maturity - 2 hours));
        oracle.setLastHour(maturity);
        _refuses(abi.encodeWithSelector(IGedhoSeries.PositionMoving.selector));
        vault.setOpenCommands(new uint256[](0));
        _refuses(abi.encodeWithSelector(IGedhoSeries.PositionMoving.selector));
        queue.setOpenRound(0);
        _refuses(noPrice);
        vm.mockCall(address(vault), abi.encodeCall(vault.assetPrice, ()), abi.encode(1600e8));
        series.settle();
        vm.warp(maturity - 1);
        vault.setHeld(true);
        queue.setOpenRound(HOUR);
        _refuses(abi.encodeWithSelector(IGedhoSeries.AlreadySettled.selector));
    }

    function _refuses(bytes memory reason) private {
        vm.expectRevert(reason);
        series.settle();
    }

    function test_needsASeries() public {
        series = _newSeries(30 days);
        vm.expectRevert(IGedhoSeries.NoSeries.selector);
        series.settle();
    }

    function test_onlyInNormalOrWithoutAShort() public {
        Status[3] memory others = [Status.Held, Status.Emergency, Status.WindDown];
        for (uint256 i; i < others.length; ++i) {
            if (others[i] == Status.Held) vault.setHeld(true);
            else vault.setBaseStatus(others[i]);
            _refuses(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, others[i]));
            vault.setHeld(false);
        }
    }

    /// @dev A late settlement uses the report of its own hour.
    function test_onlyWithTheReportOfThisHour() public {
        uint64 maturity = uint64(vm.getBlockTimestamp());
        vm.warp(maturity + 1 hours);
        _refuses(abi.encodeWithSelector(IGedhoSeries.ReportNotFresh.selector, maturity));
        oracle.setLastHour(maturity + 1 hours);
        vm.warp(maturity + 2 hours - 1);
        series.settle();
    }

    /// @dev Even if it were still fresh.
    function test_notWithAReportFromBeforeTheEnd() public {
        uint64 maturity = uint64(vm.getBlockTimestamp());
        oracle.setLastHour(maturity - 1);
        _refuses(abi.encodeWithSelector(IGedhoSeries.ReportNotFresh.selector, maturity - 1));
    }

    function test_onlyOnce() public {
        series.settle();
        vm.warp(vm.getBlockTimestamp() + 10 days);
        _refuses(abi.encodeWithSelector(IGedhoSeries.AlreadySettled.selector));
    }

    function test_mergeEndsAtSettlement() public {
        _merge(alice, 1e18);
        series.settle();
        vm.expectRevert(IGedhoSeries.AlreadySettled.selector);
        _merge(alice, 1e18);
    }

    function test_nextSeriesWaitsForTheMoney() public {
        _setMoney(10_020e6, 40.08e6, 0.09e6);
        series.settle();
        vault.setReadyForSeries(true);
        vm.expectRevert(IGedhoSeries.SeriesActive.selector);
        series.openSeries();
        usdg.mint(address(vault), 0.01e6);
        vault.collect();
        assertEq(series.openSeries(), 2);
    }

    function test_onlyTheVaultFunds() public {
        series.settle();
        address[3] memory others = [stranger, admin, address(series)];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(IGedhoSeries.NotVault.selector);
            vm.prank(others[i]);
            series.fundSeries(1, 1);
        }
    }
}
