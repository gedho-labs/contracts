// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {ReferenceSeries} from "../reference/ReferenceSeries.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Value of a pack, and how Fix and Yield share it.
contract SeriesValuesTest is SeriesSetup {
    /// @dev Any vault: rich or broken, after positive or negative funding.
    struct Case {
        uint256 openPrice;
        int256 openIndex;
        uint256 packs;
        int256 capital;
        uint256 box;
        uint256 atLighter;
        int256 index;
    }

    function _checkValues(uint256 id, uint256 pack, uint256 fix, uint256 yield) private view {
        (uint256 p, uint256 f, uint256 y) = series.packValues(id);
        assertEq(p, pack, "pack");
        assertEq(f, fix, "fix");
        assertEq(y, yield, "yield");
    }

    // ---------------------------------------------------------------- while it runs

    function test_atTheOpening() public {
        vault.setFundingIndex(-0.5e18);
        _openAt(1.25e18);
        _checkValues(1, 1e18, 1e18, 0);
    }

    function test_exampleBeforeTheEnd() public {
        _openAt(1e18);
        _setSharePrice(1.004e18);
        vault.setFundingIndex(0.004e18);
        _checkValues(1, 1.004e18, 1e18, 0.004e18);
    }

    /// @dev The index is for one FV, and a pack here has 0.8 FV.
    function test_packsOfLessThanOneShare() public {
        vault.setFundingIndex(0.1e18);
        _openAt(1.25e18);
        _setSharePrice(1.26e18);
        vault.setFundingIndex(0.11e18);
        _checkValues(1, 1.008e18, 1e18, 0.008e18);
    }

    function test_negativeFunding() public {
        _openAt(1e18);
        _setSharePrice(0.997e18);
        vault.setFundingIndex(-0.003e18);
        _checkValues(1, 0.997e18, 0.997e18, 0);
    }

    function test_yieldIsNotMoreThanThePack() public {
        _openAt(1e18);
        _setSharePrice(0.003e18);
        vault.setFundingIndex(0.004e18);
        _checkValues(1, 0.003e18, 0, 0.003e18);
        _setSharePrice(0);
        _checkValues(1, 0, 0, 0);
    }

    function test_unknownSeries() public {
        _openAt(1e18);
        uint256[3] memory ids = [uint256(0), 2, type(uint256).max];
        for (uint256 i; i < ids.length; ++i) {
            vm.expectRevert(IGedhoSeries.NoSeries.selector);
            series.packValues(ids[i]);
        }
    }

    // ---------------------------------------------------------------- after the settlement

    /// @dev Yield stays the USDG that it is. Fix moves with FV.
    function test_afterTheSettlement() public {
        _openAt(1e18);
        _split(alice, 10_000e18);
        _setMoney(10_020e6, 40.08e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        series.settle();
        (uint256 pack, uint256 fix, uint256 yield) = series.packValues(1);
        assertEq(yield, 0.004e18);
        assertApproxEqAbs(fix, 1e18, 2);
        assertEq(pack, fix + yield);

        uint256 fixShares = series.seriesInfo(1).fixShares;
        vault.setFundingIndex(0.5e18);
        _setSharePrice(2e18);
        fix = fixShares * vault.sharePrice() / 10_000e18;
        _checkValues(1, fix + 0.004e18, fix, 0.004e18);
    }

    function test_afterASettlementWithoutPacks() public {
        _openAt(1e18);
        _mature();
        series.settle();
        _checkValues(1, 0, 0, 0);
    }

    // ---------------------------------------------------------------- any vault

    function _bound(Case memory c) private pure {
        c.openPrice = bound(c.openPrice, 0.01e18, 10e18);
        c.openIndex = bound(c.openIndex, -10e18, 10e18);
        c.capital = bound(c.capital, -5000e6, 50_000e6);
        c.box = bound(c.box, 0, 10_000e6);
        c.atLighter = bound(c.atLighter, 0, c.box);
        c.index = c.openIndex + bound(c.index, -2e18, 2e18);
    }

    /// @dev Both parts are never negative and make the pack. The same as the reference.
    function testFuzz_fixAndYieldMakeThePack(Case memory c) public {
        _bound(c);
        vault.setFundingIndex(c.openIndex);
        Series memory s = _openAt(c.openPrice);
        ReferenceSeries.Series memory expected =
            ReferenceSeries.Series(s.sharesPerPack, c.openIndex);
        _setMoney(c.capital, c.box, 0);
        vault.setFundingIndex(c.index);

        (uint256 pack, uint256 fix, uint256 yield) =
            ReferenceSeries.values(expected, vault.sharePrice(), c.index);
        _checkValues(1, pack, fix, yield);
        assertEq(fix + yield, pack);
        assertLe(yield, pack);
        if (c.index <= c.openIndex) assertEq(yield, 0);
    }

    /// @dev The settlement moves no value between Fix, Yield, and the other owners of FV, however the
    /// vault did and wherever its money is.
    function testFuzz_settlementMovesNoValue(Case memory c) public {
        _bound(c);
        vault.setFundingIndex(c.openIndex);
        Series memory s = _openAt(c.openPrice);
        c.packs = bound(c.packs, 1, (SHARES - 1) * 1e18 / s.sharesPerPack);
        uint256 locked = _split(alice, c.packs);
        _setMoney(c.capital, c.box, c.atLighter);
        vault.setFundingIndex(c.index);
        _mature();

        (uint256 pack, uint256 fix, uint256 yield) = series.packValues(1);
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();
        uint256 price = vault.sharePrice();
        series.settle();
        s = series.seriesInfo(1);

        // Yield: the value before, in USDG, or the whole box.
        uint256 owed = yield * c.packs / 1e30;
        assertEq(s.yieldUsdg, owed < c.box ? owed : c.box);
        // All FV: the same price, and only rounding for them.
        uint256 left = vault.effectiveSupply();
        assertEq(vault.nav(), nav - int256(s.yieldUsdg));
        assertEq(supply - left, locked - s.fixShares);
        if (nav > 0) {
            assertGe(uint256(vault.nav()) * supply, uint256(nav) * left);
            assertLe(vault.sharePrice() - price, price / (left / 1e18) / 1e18 + 1);
        }
        // Fix: the rest of the packs. What the box could not pay stays with it.
        uint256 value = s.fixShares * price / 1e18 + s.yieldUsdg * 1e12;
        // One unit for each pack and each share, and one share unit.
        uint256 tolerance = (c.packs + locked + price) / 1e18 + 4;
        assertGe(value + tolerance, pack * c.packs / 1e18);
        assertApproxEqAbs(value, locked * price / 1e18, tolerance);
        if (owed <= c.box) {
            // Less than one USDG unit of Yield stays with Fix.
            uint256 fixValue = s.fixShares * price / 1e18;
            assertApproxEqAbs(fixValue, fix * c.packs / 1e18, 1e12 + tolerance);
        }
        assertEq(vault.balanceOf(address(series)), s.fixShares);
        assertEq(s.lockedShares, s.fixShares);
    }
}
