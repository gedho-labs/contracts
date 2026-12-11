// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series, WithdrawalPurpose, WithdrawalTicket} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ReferenceSeries} from "../reference/ReferenceSeries.sol";
import {SeriesSetup} from "../series/SeriesSetup.sol";
import {VaultSetup} from "../vault/VaultSetup.sol";
import {SettlementHandler} from "./SettlementHandler.sol";
import {VaultBookInvariants} from "./VaultBook.t.sol";

/// @notice A vault with its position, and series of one day.
/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 128
contract SettlementInvariantTest is VaultBookInvariants, SeriesSetup {
    SettlementHandler internal life;

    function _seriesLength() internal pure override returns (uint256) {
        return 1 days;
    }

    function _addresses()
        internal
        override(SeriesSetup, VaultSetup)
        returns (VaultAddresses memory)
    {
        return SeriesSetup._addresses();
    }

    function _deploy() internal override(SeriesSetup, VaultSetup) {
        SeriesSetup._deploy();
    }

    function setUp() public override {
        super.setUp();
        _openPosition();
        vault.recordBook();
        address[] memory owners = new address[](2);
        (owners[0], owners[1]) = (alice, bob);
        vm.startPrank(alice);
        vault.transfer(bob, 3000e18);
        vm.stopPrank();
        vm.prank(bob);
        vault.approve(address(series), type(uint256).max);
        _open();
        // Most shares are in packs from the start.
        _split(alice, 6000e18);
        _split(bob, 2500e18);

        life = new SettlementHandler(
            vault, lighter, feed, usdg, asset, START_PRICE, series, oracle, owners
        );
        handler = life;
        targetContract(address(life));
    }

    /// @dev The actions of the random order take effect.
    function test_actionsTakeEffect() public {
        life.fund(2e8);
        life.sweep();
        life.split(0, 100e18 + 1);
        life.merge(1, 50e18 + 1);
        life.moveToken(0, 1, true, 10e18);
        life.lose(50e6);
        life.settle(false, false, false);
        life.redeemFix(0, 1, 5);
        life.redeemYield(0, 1, 5);
        life.openNext();
        assertEq(life.done("done settlement"), 0);
        assertEq(life.done("paid Fix"), 0);

        life.deposit(0);
        life.settle(true, false, true);
        assertEq(life.done("done settlement"), 1);
        assertEq(life.done("waiting Yield"), 1);
        life.settle(false, false, false);
        life.redeemYield(0, 1, 5);
        life.redeemFix(1, 1, 1000e18 + 1);
        life.openNext();
        assertEq(life.done("refused Yield"), 1);
        assertEq(life.done("done open"), 0);
        // Money that the series did not ask for pays it.
        life.processLighter(type(uint64).max);
        life.withdrawWithKey(40e6);
        life.report();
        life.finishWithdrawals();
        life.collect();
        life.collect();
        life.redeemYield(0, 1, 1000e18 + 1);
        life.openNext();
        assertEq(life.done("paid Yield"), 1);
        assertEq(life.done("paid Fix"), 1);
        assertEq(life.done("done open"), 1);

        life.split(1, 100e18 + 1);
        life.loseNearlyAll(0, false);
        life.loseNearlyAll(1e6, false);
        life.waitForTheEnd();
        life.settle(false, true, true);
        assertEq(life.done("done settlement"), 2);
        assertEq(life.done("no Fix"), 1);
        assertEq(life.done("done loss"), 1);
        assertEq(life.done("done large loss"), 1);
        assertEq(life.done("done split"), 2);
        assertEq(life.done("done merge"), 1);
    }

    // ---------------------------------------------------------------- always true

    /// @dev As many Fix as Yield as packs while the series runs.
    function invariant_sameNumberOfFixAndYield() public view {
        Series memory s = series.seriesInfo(series.currentSeries());
        if (s.settled) return;
        assertEq(ISeriesToken(s.fix).totalSupply(), s.packs);
        assertEq(ISeriesToken(s.yield).totalSupply(), s.packs);
    }

    function invariant_lockedSharesCoverThePacks() public view {
        uint256 id = series.currentSeries();
        Series memory s = series.seriesInfo(id);
        if (s.settled) return;
        uint256 needed = s.sharesPerPack * s.packs;
        assertGe(s.lockedShares * 1e18, needed);
        assertLe(s.lockedShares * 1e18, needed + life.steps(id) * 1e18 + 2e18);
    }

    /// @dev Both parts are never negative and make the pack. While the series runs as in the reference,
    /// and after it what the owners can claim.
    function invariant_fixAndYieldMakeThePack() public view {
        uint256 price = vault.sharePrice();
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            Series memory s = series.seriesInfo(id);
            (uint256 pack, uint256 fix, uint256 yield) = series.packValues(id);
            uint256 expectedFix;
            uint256 expectedYield;
            if (!s.settled) {
                uint256 expectedPack;
                (expectedPack, expectedFix, expectedYield) = ReferenceSeries.values(
                    ReferenceSeries.Series(s.sharesPerPack, s.indexAtOpen),
                    price,
                    vault.fundingIndex()
                );
                assertEq(pack, expectedPack);
            } else if (s.packsAtSettlement != 0) {
                expectedFix = s.fixShares * price / s.packsAtSettlement;
                expectedYield = s.yieldUsdg * 1e30 / s.packsAtSettlement;
            }
            assertEq(fix, expectedFix);
            assertEq(yield, expectedYield);
            assertEq(fix + yield, pack);
        }
    }

    /// @dev Sweeps that became a payment are not open, and the same money is not asked for twice.
    function invariant_openSweeps() public view {
        uint256 open;
        for (uint256 id = vault.tickets(); id > 0; --id) {
            WithdrawalTicket memory t = vault.ticket(id);
            if (t.purpose == WithdrawalPurpose.FundingSweep) open += t.amount - t.received;
        }
        assertEq(vault.sweepsOpen(), open);
    }

    /// @dev Exactly what is locked or not claimed.
    function invariant_seriesHoldsItsShares() public view {
        uint256 expected;
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            Series memory s = series.seriesInfo(id);
            expected += s.lockedShares;
            if (s.settled) assertEq(s.lockedShares, s.fixShares - life.sharesPaid(id));
        }
        assertEq(vault.balanceOf(address(series)), expected);
    }

    /// @dev Exactly the Yield that arrived and was not claimed.
    function invariant_seriesHoldsItsUsdg() public view {
        uint256 expected;
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            Series memory s = series.seriesInfo(id);
            assertLe(s.yieldUsdgFunded, s.yieldUsdg);
            expected += s.yieldUsdgFunded - life.usdgPaid(id);
        }
        assertEq(usdg.balanceOf(address(series)), expected);
    }

    /// @dev What is missing in the last series is on its ticket. All older ones are paid.
    function invariant_ticketIsWhatIsMissing() public view {
        uint256 id = series.currentSeries();
        Series memory s = series.seriesInfo(id);
        if (!s.settled) assertEq(vault.seriesTicket(), 0);
        assertEq(_openPayment(), s.yieldUsdg - s.yieldUsdgFunded);
        while (--id > 0) {
            s = series.seriesInfo(id);
            assertEq(s.yieldUsdg, s.yieldUsdgFunded);
        }
    }

    /// @dev Every fee that was charged is in the vault, at Lighter, or at the treasury.
    function invariant_feeIsKept() public view {
        (uint256 cash, uint256 receivable,) = vault.fees();
        assertEq(cash + receivable + life.feeSent(), life.feeCharged());
        assertEq(usdg.balanceOf(treasury), life.feeSent());
    }

    /// @dev Everything that is settled and paid can be claimed by its owners, down to rounding.
    function afterInvariant() public {
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            Series memory s = series.seriesInfo(id);
            if (!s.settled || s.yieldUsdgFunded < s.yieldUsdg) continue;
            for (uint256 i; i < life.ownerCount(); ++i) {
                life.redeemYield(i, id, type(uint256).max);
                life.redeemFix(i, id, type(uint256).max);
            }
            assertEq(ISeriesToken(s.fix).totalSupply(), 0);
            assertEq(ISeriesToken(s.yield).totalSupply(), 0);
            if (s.packsAtSettlement == 0) continue;
            assertLe(s.fixShares - life.sharesPaid(id), life.claims(id));
            assertLe(s.yieldUsdg - life.usdgPaid(id), life.claims(id));
        }
        invariant_seriesHoldsItsUsdg();
        invariant_seriesHoldsItsShares();
    }
}

/// @notice The same life with a fee of 10%.
/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 128
contract SettlementWithFeeInvariantTest is SettlementInvariantTest {
    constructor() {
        initialFee = FEE;
    }

    /// @dev The fee is charged and sent in the random order.
    function test_feeTakesEffect() public {
        life.fund(2e8);
        life.settle(false, false, true);
        assertEq(life.done("done fee"), 1);
        life.processLighter(type(uint64).max);
        life.finishWithdrawals();
        life.collect();
        life.sendFee();
        assertEq(life.done("done send fee"), 1);
        assertGt(life.feeSent(), 0);
    }
}
