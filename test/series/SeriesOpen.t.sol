// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {TokenNames} from "../../src/libraries/TokenNames.sol";
import {SeriesToken} from "../../src/series/SeriesToken.sol";
import {Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

contract SeriesOpenTest is SeriesSetup {
    function test_start() public view {
        assertEq(series.currentSeries(), 0);
        assertEq(series.seriesInfo(0).fix, address(0));
        assertEq(vault.sharePrice(), 1e18);
    }

    // ---------------------------------------------------------------- result

    function test_anyoneOpens() public {
        vault.setFundingIndex(-0.25e18);
        _setSharePrice(1.25e18);
        vm.warp(HOUR + 42 minutes);
        vm.prank(stranger);
        assertEq(series.openSeries(), 1);

        assertEq(series.currentSeries(), 1);
        Series memory s = series.seriesInfo(1);
        assertEq(s.openedAt, HOUR + 42 minutes);
        assertEq(s.maturity, HOUR + 30 days, "from the reported hour");
        assertEq(s.sharePriceAtOpen, 1.25e18);
        assertEq(s.indexAtOpen, -0.25e18);
        assertEq(s.sharesPerPack, 0.8e18);
        assertEq(s.packs, 0);
        assertEq(s.lockedShares, 0);
        assertFalse(s.settled);
    }

    function test_namesOfTheTokens() public {
        series.openSeries();
        (ISeriesToken fix, ISeriesToken yield) = _tokens();
        assertEq(fix.name(), "ETH Gedho Fix-17DEC2026");
        assertEq(fix.symbol(), "gFIX-ETH-17DEC2026");
        assertEq(yield.name(), "ETH Gedho Yield-17DEC2026");
        assertEq(yield.symbol(), "gYIELD-ETH-17DEC2026");
        assertEq(fix.series(), address(series));
        assertEq(yield.series(), address(series));
        assertEq(fix.decimals(), 18);
        assertEq(yield.decimals(), 18);
        assertEq(fix.totalSupply(), 0);
        assertEq(yield.totalSupply(), 0);
    }

    function test_addressesOfTheTokens() public {
        uint256 end = HOUR + 30 days;
        address fix =
            _tokenAddress(1, TokenNames.fixName("ETH", end), TokenNames.fixSymbol("ETH", end));
        address yield =
            _tokenAddress(1, TokenNames.yieldName("ETH", end), TokenNames.yieldSymbol("ETH", end));
        _setSharePrice(1.25e18);
        vault.setFundingIndex(-0.25e18);
        vm.expectEmit(address(series));
        emit IGedhoSeries.SeriesOpened(1, fix, yield, uint64(end), 1.25e18, -0.25e18, 0.8e18, 0);
        series.openSeries();
        Series memory s = series.seriesInfo(1);
        assertEq(s.fix, fix);
        assertEq(s.yield, yield);
    }

    function _tokenAddress(uint256 seriesId, string memory name, string memory symbol)
        private
        view
        returns (address)
    {
        bytes32 code = keccak256(
            abi.encodePacked(type(SeriesToken).creationCode, abi.encode(name, symbol))
        );
        return vm.computeCreate2Address(bytes32(seriesId), code, address(series));
    }

    /// @dev One pack is never worth more than 1 USD when the series opens.
    function testFuzz_packIsOneUsd(uint256 price) public {
        price = bound(price, 0.01e18, 100e18);
        _setSharePrice(price);
        (, Series memory s) = _open();
        assertEq(s.sharePriceAtOpen, vault.sharePrice());
        assertEq(s.sharesPerPack, uint256(1e36) / s.sharePriceAtOpen);
        uint256 value = s.sharesPerPack * s.sharePriceAtOpen;
        assertLe(value, 1e36);
        assertGt(value + s.sharePriceAtOpen, 1e36);
    }

    function test_nextSeries() public {
        (, Series memory first) = _open();
        vm.warp(first.maturity);
        oracle.setLastHour(first.maturity);
        series.setSettled(40e6, 40e6);
        _setSharePrice(2e18);
        vault.setFundingIndex(0.1e18);
        vm.expectRevert(IGedhoSeries.ResetMissing.selector);
        series.openSeries();
        vault.setReadyForSeries(true);

        (uint256 id, Series memory second) = _open();
        assertEq(id, 2);
        assertEq(second.sharesPerPack, 0.5e18);
        assertEq(second.indexAtOpen, 0.1e18);
        assertEq(second.maturity, first.maturity + 30 days);
        assertEq(ISeriesToken(second.fix).name(), "ETH Gedho Fix-16JAN2027");
        assertEq(ISeriesToken(second.yield).symbol(), "gYIELD-ETH-16JAN2027");
        assertEq(series.seriesInfo(1).fix, first.fix, "the old series stays");
        assertNotEq(first.fix, second.fix);
        assertNotEq(first.yield, second.yield);
    }

    /// @dev A new fee counts from the next series. The running one keeps the fee it opened with.
    function test_feeOfTheSeriesIsTheFeeWhenItOpened() public {
        _throughTimelock(timelock72, address(control), abi.encodeCall(control.setFee, (FEE)));
        vm.warp(HOUR);
        (, Series memory first) = _open();
        assertEq(first.feeRate, FEE);
        _throughTimelock(timelock72, address(control), abi.encodeCall(control.setFee, (0.2e18)));
        assertEq(series.seriesInfo(1).feeRate, FEE, "the running series keeps its fee");

        vm.warp(first.maturity);
        oracle.setLastHour(first.maturity);
        series.setSettled(0, 0);
        vault.setReadyForSeries(true);
        (, Series memory second) = _open();
        assertEq(second.feeRate, 0.2e18);
        assertEq(series.seriesInfo(1).feeRate, FEE);
    }

    // ---------------------------------------------------------------- conditions

    /// @dev Everything is wrong at first, and is repaired in the order of the checks.
    function test_orderOfTheConditions() public {
        series.openSeries();
        vm.warp(HOUR + 2 hours);
        vault.setHeld(true);
        vm.mockCall(address(lighter), abi.encodeCall(lighter.desertMode, ()), abi.encode(true));
        vault.setOpenCommands(new uint256[](1));
        queue.setOpenRound(HOUR);
        bytes memory noPrice = abi.encodeWithSelector(IVaultErrors.PriceStale.selector, 0);
        vm.mockCallRevert(address(vault), abi.encodeCall(vault.assetPrice, ()), noPrice);
        _setSharePrice(0);

        _refuses(abi.encodeWithSelector(IGedhoSeries.SeriesActive.selector));
        series.setSettled(0, 0);
        _refuses(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.Held));
        vault.setHeld(false);
        _refuses(abi.encodeWithSelector(IGedhoSeries.LighterStopped.selector));
        vm.mockCall(address(lighter), abi.encodeCall(lighter.desertMode, ()), abi.encode(false));
        _refuses(abi.encodeWithSelector(IGedhoSeries.ReportNotFresh.selector, HOUR));
        oracle.setLastHour(HOUR + 2 hours);
        _refuses(abi.encodeWithSelector(IGedhoSeries.PositionMoving.selector));
        vault.setOpenCommands(new uint256[](0));
        _refuses(abi.encodeWithSelector(IGedhoSeries.PositionMoving.selector));
        queue.setOpenRound(0);
        _refuses(abi.encodeWithSelector(IGedhoSeries.ResetMissing.selector));
        vault.setReadyForSeries(true);
        _refuses(noPrice);
        vm.mockCall(address(vault), abi.encodeCall(vault.assetPrice, ()), abi.encode(1600e8));
        _refuses(abi.encodeWithSelector(IGedhoSeries.SharesWorthless.selector));
        _setSharePrice(1e18);
        assertEq(series.openSeries(), 2);
    }

    function _refuses(bytes memory reason) private {
        vm.expectRevert(reason);
        series.openSeries();
    }

    function test_notWhileASeriesRuns() public {
        series.openSeries();
        vm.expectRevert(IGedhoSeries.SeriesActive.selector);
        series.openSeries();
    }

    function test_notBeforeSettlement() public {
        (, Series memory s) = _open();
        vm.warp(s.maturity + 1);
        oracle.setLastHour(s.maturity);
        vm.expectRevert(IGedhoSeries.SeriesActive.selector);
        series.openSeries();
    }

    function test_notBeforeAllYieldIsPaid() public {
        series.openSeries();
        series.setSettled(40e6, 40e6 - 1);
        vm.expectRevert(IGedhoSeries.SeriesActive.selector);
        series.openSeries();
        series.setSettled(40e6, 40e6);
        vault.setReadyForSeries(true);
        series.openSeries();
    }

    function test_moreThanAllYieldIsPaidToo() public {
        series.openSeries();
        series.setSettled(40e6, 40e6 + 1);
        vault.setReadyForSeries(true);
        series.openSeries();
    }

    function test_onlyInNormal() public {
        Status[4] memory others = [Status.Held, Status.Emergency, Status.NoShort, Status.WindDown];
        for (uint256 i; i < others.length; ++i) {
            if (others[i] == Status.Held) vault.setHeld(true);
            else vault.setBaseStatus(others[i]);
            vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, others[i]));
            series.openSeries();
            vault.setHeld(false);
        }
    }

    function test_notAfterLighterStopped() public {
        vm.mockCall(address(lighter), abi.encodeCall(lighter.desertMode, ()), abi.encode(true));
        vm.expectRevert(IGedhoSeries.LighterStopped.selector);
        series.openSeries();
    }

    function test_onlyWithTheReportOfThisHour() public {
        vm.warp(HOUR + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.ReportNotFresh.selector, HOUR));
        series.openSeries();
        vm.warp(HOUR + 1 hours - 1);
        series.openSeries();
    }

    function test_notWithAnOpenCommand() public {
        uint256[] memory commands = new uint256[](1);
        commands[0] = 7;
        vault.setOpenCommands(commands);
        vm.expectRevert(IGedhoSeries.PositionMoving.selector);
        series.openSeries();
    }

    function test_notDuringARound() public {
        queue.setOpenRound(HOUR);
        vm.expectRevert(IGedhoSeries.PositionMoving.selector);
        series.openSeries();
    }

    function test_notWithoutAReset() public {
        vault.setReadyForSeries(false);
        vm.expectRevert(IGedhoSeries.ResetMissing.selector);
        series.openSeries();
    }

    function test_notWithoutAGoodPrice() public {
        vault.setGoodPrice(0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.Held));
        series.openSeries();
    }

    /// @dev A bad price already holds the vault. This is the second line of defence.
    function test_asksForThePriceItself() public {
        bytes memory reason = abi.encodeWithSelector(IVaultErrors.PriceStale.selector, 0);
        vm.mockCallRevert(address(vault), abi.encodeCall(vault.assetPrice, ()), reason);
        vm.expectRevert(reason);
        series.openSeries();
    }

    function test_notWhenSharesAreWorthless() public {
        _setSharePrice(0);
        assertEq(vault.sharePrice(), 0);
        vm.expectRevert(IGedhoSeries.SharesWorthless.selector);
        series.openSeries();
    }
}
