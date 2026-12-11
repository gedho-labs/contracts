// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Vm} from "forge-std/Vm.sol";

import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Series} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice A fee of 10%. 10,020 FV, all worth 1 USD when the first series opens; 10,000 of them are split
/// by `alice`. The capital is at Lighter.
abstract contract ProtocolFeeSetup is SeriesSetup {
    /// @dev 10,020 FV: a rise of the index is worth 1.002 times as many USD as for 10,000.
    uint256 internal constant SUPPLY = 10_020e18;

    constructor() {
        initialFee = FEE;
    }

    function setUp() public virtual override {
        super.setUp();
        _setMoney(10_020e6, 0, 0);
        assertEq(vault.effectiveSupply(), SUPPLY);
        _openNext();
        _split(alice, 10_000e18);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Funding of the vault, in USD for all shares. The box comes to the vault at once.
    function _fund(int256 usd) internal {
        vault.applyFunding(uint64(block.timestamp), usd);
        Book memory b = vault.book();
        if (b.boxReceivable > 0) {
            uint256 arrived = uint256(b.boxReceivable);
            (b.boxCash, b.boxReceivable) = (b.boxCash + arrived, 0);
            deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + arrived);
        }
        vault.setBook(b);
    }

    /// @return fee Charged by this settlement.
    function _settle() internal returns (uint256 fee) {
        _mature();
        (uint256 cash, uint256 receivable,) = vault.fees();
        series.settle();
        (uint256 cashAfter, uint256 receivableAfter,) = vault.fees();
        return cashAfter + receivableAfter - cash - receivable;
    }

    function _openNext() internal returns (Series memory s) {
        vault.setReadyForSeries(true);
        (, s) = _open();
    }

    function _peak() internal view returns (int256 peak) {
        (,, peak) = vault.fees();
    }
}

/// @notice The protocol fee of a series, charged when it is settled. The Funding Box is in the vault, so
/// every series is paid at once.
contract ProtocolFeeTest is ProtocolFeeSetup {
    // ---------------------------------------------------------------- the rise above the peak

    /// @dev Covers AE1. 10% of the 120 USD that remain, not of the 180 USD of positive funding. The index
    /// of 10,020 FV is rounded down, so the fee is one unit below 12 USD.
    function test_feeOfTheNetRise() public {
        _fund(100e6);
        _fund(-60e6);
        _fund(80e6);
        int256 index = vault.fundingIndex();
        _mature();
        vm.expectEmit(address(vault));
        emit IVaultEvents.FeeCharged(1, 12e6 - 1, 12e6 - 1, index - 1_197_604_690_618_763);
        series.settle();
        (uint256 cash, uint256 receivable,) = vault.fees();
        assertEq(cash, 12e6 - 1);
        assertEq(receivable, 0);
        assertEq(_peak(), vault.fundingIndex(), "the peak is the index after the fee");
        assertEq(vault.book().boxCash, 120e6 - (12e6 - 1) - series.seriesInfo(1).yieldUsdg);
    }

    /// @dev Covers AE2 in one series: down 50 USD and up 50 USD again.
    function test_noFeeForARiseToTheStart() public {
        _fund(-50e6);
        _fund(50e6);
        assertEq(_settle(), 0);
    }

    /// @dev Covers AE2 across series. The second series lost 50 USD, the third earns it back: no fee, and
    /// the peak of the first series stays.
    function test_noFeeForARiseToTheOldPeak() public {
        _fund(100e6);
        assertApproxEqAbs(_settle(), 10e6, 1);
        int256 peak = _peak();

        _openNext();
        _fund(-50e6);
        assertEq(_settle(), 0);
        assertEq(_peak(), peak, "a loss does not lower the peak");

        _openNext();
        _fund(50e6);
        assertEq(_settle(), 0);
        assertEq(_peak(), peak);

        _openNext();
        _fund(30e6);
        assertApproxEqAbs(_settle(), 3e6, 1, "only above the peak");
        assertGt(_peak(), peak);
    }

    /// @dev Only the part above the old peak counts when the series opens below it.
    function test_seriesThatOpensBelowThePeak() public {
        _fund(100e6);
        _settle();
        _fund(-40e6);
        _openNext();
        _fund(100e6);
        assertApproxEqAbs(_settle(), 6e6, 1);
    }

    /// @dev Funding between a settlement and the next series is never charged.
    function test_fundingBetweenSeriesIsFree() public {
        _fund(100e6);
        _settle();
        _fund(50e6);
        _openNext();
        _fund(20e6);
        assertApproxEqAbs(_settle(), 2e6, 1);
    }

    // ---------------------------------------------------------------- Fix and the capital

    /// @dev Value of all Fix of the first series when it is settled, USD with 18 decimals.
    function _fixValue() internal view returns (uint256) {
        return series.seriesInfo(1).fixShares * vault.sharePrice() / 1e18;
    }

    /// @dev Covers AE3. Fix gets what it gets without a fee, up to the rounding of the Yield to a unit of
    /// USDG. Yield pays the part of the fee of the FV in packs.
    function test_fixKeepsItsValue() public {
        uint256 snapshot = vm.snapshotState();
        _fund(100e6);
        uint256 fee = _settle();
        uint256 fix = _fixValue();
        uint256 yieldUsdg = series.seriesInfo(1).yieldUsdg;

        vm.revertToState(snapshot);
        series.setFeeRate(0);
        _fund(100e6);
        assertEq(_settle(), 0);
        uint256 fixWithoutFee = _fixValue();
        uint256 yieldWithoutFee = series.seriesInfo(1).yieldUsdg;

        assertApproxEqAbs(fix, fixWithoutFee, 1e12, "Fix, within a unit of USDG");
        assertApproxEqAbs(fix, 10_000e18, 1e12, "Fix is worth the 10,000 USD of its packs");
        // 10,000 of the 10,020 FV are in packs: their Yield pays that part of the fee.
        assertApproxEqAbs(yieldWithoutFee - yieldUsdg, fee * 10_000 / 10_020, 1);
        assertEq(yieldWithoutFee, 99_800_399);
    }

    /// @dev Whatever the funding and the packs, the fee changes the value of all Fix by less than a unit of
    /// USDG.
    function testFuzz_fixKeepsItsValue(int256 funding, uint256 packs) public {
        funding = bound(funding, -500e6, 2000e6);
        packs = bound(packs, 1e18, 10_000e18);
        if (packs < 10_000e18) _merge(alice, 10_000e18 - packs);
        uint256 snapshot = vm.snapshotState();
        _fund(funding);
        _settle();
        uint256 fix = _fixValue();

        vm.revertToState(snapshot);
        series.setFeeRate(0);
        _fund(funding);
        _settle();
        assertApproxEqAbs(fix, _fixValue(), 1e12);
    }

    /// @dev A loss and a cost after the fee of the series before. The fee is paid by the box, never by the
    /// capital.
    function test_capitalNeverPays() public {
        _fund(100e6);
        _settle();
        _openNext();
        _fund(100e6);
        vault.chargeCost(1, 30e6);
        _fund(-20e6);
        Book memory before = vault.book();
        _mature();
        uint256 fee = _settle();
        assertApproxEqAbs(fee, 5e6, 1);
        Book memory b = vault.book();
        assertEq(b.adjustment, before.adjustment, "C");
        assertEq(
            b.collateral + int256(b.capitalCash), before.collateral + int256(before.capitalCash)
        );
        assertEq(b.collateral, before.collateral, "D");
        assertEq(b.capitalCash, before.capitalCash, "M");
    }

    // ---------------------------------------------------------------- the rate

    /// @dev Without a fee nothing is charged and no event is emitted; the peak still moves.
    function test_zeroFee() public {
        series.setFeeRate(0);
        _fund(100e6);
        vm.recordLogs();
        assertEq(_settle(), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], IVaultEvents.FeeCharged.selector);
        }
        assertEq(_peak(), vault.fundingIndex());
    }

    /// @dev A fee changed during a series counts from the next one.
    function test_newFeeFromTheNextSeries() public {
        _throughTimelock(timelock72, address(control), abi.encodeCall(control.setFee, (0.2e18)));
        _fund(100e6);
        assertApproxEqAbs(_settle(), 10e6, 1);
        _openNext();
        _fund(100e6);
        assertApproxEqAbs(_settle(), 20e6, 1);
    }

    function test_highestFee() public {
        series.setFeeRate(0.2e18);
        _fund(100e6);
        assertApproxEqAbs(_settle(), 20e6, 1);
    }

    // ---------------------------------------------------------------- edges

    /// @dev The fee is for the whole vault, also without packs.
    function test_seriesWithoutPacks() public {
        _merge(alice, 10_000e18);
        _fund(100e6);
        assertApproxEqAbs(_settle(), 10e6, 1);
        assertEq(_peak(), vault.fundingIndex());
    }

    /// @dev An empty box pays nothing, and the settlement does not fail.
    function test_emptyBox() public {
        vault.setFundingIndex(0.01e18);
        assertEq(_settle(), 0);
        assertTrue(series.seriesInfo(1).settled);
        assertEq(_peak(), 0.01e18);
    }
}
