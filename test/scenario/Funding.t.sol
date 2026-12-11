// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {Book, Report, ReportKind} from "../../src/types/GedhoTypes.sol";
import {ReferenceSeries} from "../reference/ReferenceSeries.sol";
import {ReferenceVault} from "../reference/ReferenceVault.sol";
import {Environment} from "./Environment.sol";

/// @notice Funding of a whole series reaches the right token: positive funding Yield, negative funding
/// Fix. Alice deposits 10,000 USD, keeps 10,000 Fix and sells 10,000 Yield to Bob for 40 USD.
contract FundingScenarioTest is Environment {
    using ReferenceSeries for ReferenceSeries.Series;

    uint256 internal constant HOURS = 720;
    uint256 internal constant PACKS = 10_000;
    uint256 internal constant SOLD_FOR = 40e6;
    /// @dev Every hour is rounded, at most one unit in the account and one in the value.
    uint256 internal constant CENT = 0.01e6;

    ReferenceSeries.Series internal series;
    uint256 internal firstHour;

    function setUp() public override {
        super.setUp();
        series = _openSeries();
        firstHour = vault.lastHour();
    }

    function _openSeries() private view returns (ReferenceSeries.Series memory) {
        return ReferenceSeries.open(vault.sharePrice(), vault.fundingIndex());
    }

    /// @dev Funding for 1 ETH that gives `total` USDG to the whole short.
    function _perEth(int256 total) private view returns (int256) {
        return total * 1e20 / int256(vault.book().shortSize);
    }

    /// @dev Spreads `total` evenly. When a report is outside of the limits, Admin approves it after a
    /// day, with the longest allowance. Later reports wait and follow in order.
    /// @return held How many reports were outside.
    function _run(int256 total) private returns (uint256 held) {
        vm.pauseGasMetering();
        int256 perEth = _perEth(total) / int256(HOURS);
        bool waiting;
        for (uint256 i; i < HOURS || waiting; ++i) {
            if (i % 24 == 0) _refresh();
            if (i < HOURS) _silentHour(perEth, _fills());
            else _wait(1 hours);
            if (waiting) {
                if (vm.getBlockTimestamp() < vault.exceptionalReadyAt()) continue;
                _executeHeld();
                waiting = false;
            }
            if (_deliver() == ReferenceVault.Outcome.Limit) {
                vault.approveExceptional(
                    uint64(
                        vm.getBlockTimestamp() + P.EXCEPTIONAL_REPORT_DELAY
                            + P.MAX_FUNDING_ALLOWANCE
                    )
                );
                waiting = true;
                ++held;
                continue;
            }
            _checkMoney();
            _checkCash();
            _checkBox();
        }
        assertEq(vault.lastHour(), firstHour + HOURS * 1 hours, "every hour");
    }

    /// @dev The box covers what Yield of every share would get.
    function _checkBox() private view {
        Book memory b = vault.book();
        int256 gain = vault.fundingIndex() - series.indexAtOpen;
        int256 box = int256(b.boxCash) + b.boxReceivable;
        assertGe(box * 1e30, gain * int256(SUPPLY), "box");
    }

    function _usd(uint256 perPack) private pure returns (uint256) {
        return perPack * PACKS / 1e12;
    }

    /// @param fix What Alice gets for Fix. @param yield What Bob gets for Yield.
    function _assertResult(uint256 fix, uint256 yield) private view {
        (uint256 packValue, uint256 fixValue, uint256 yieldValue) =
            series.values(vault.sharePrice(), vault.fundingIndex());
        assertEq(fixValue + yieldValue, packValue);
        assertApproxEqAbs(_usd(fixValue), fix, CENT, "Fix");
        assertApproxEqAbs(_usd(yieldValue), yield, CENT, "Yield");
    }

    function _result() private view returns (int256 alice, int256 bob) {
        (, uint256 fix, uint256 yield) = series.values(vault.sharePrice(), vault.fundingIndex());
        alice = int256(_usd(fix) + SOLD_FOR);
        bob = int256(_usd(yield)) - int256(SOLD_FOR);
    }

    function _assertAliceAndBob(int256 alice, int256 bob) private view {
        (int256 s, int256 b) = _result();
        assertApproxEqAbs(s, alice, CENT, "Alice");
        assertApproxEqAbs(b, bob, CENT, "Bob");
    }

    function test_positiveFundingGoesToYield() public {
        _run(80e6);
        _assertResult(10_000e6, 80e6);
        _assertAliceAndBob(10_040e6, 40e6);
    }

    function test_expectedFundingPaysThePriceOfYield() public {
        _run(40e6);
        _assertResult(10_000e6, 40e6);
        _assertAliceAndBob(10_040e6, 0);
    }

    function test_noFunding() public {
        _run(0);
        _assertResult(10_000e6, 0);
        _assertAliceAndBob(10_040e6, -40e6);
    }

    function test_negativeFundingGoesToFix() public {
        _run(-30e6);
        _assertResult(9970e6, 0);
        _assertAliceAndBob(10_010e6, -40e6);
    }

    function test_largeNegativeFundingGoesToFix() public {
        _run(-200e6);
        _assertResult(9800e6, 0);
        _assertAliceAndBob(9840e6, -40e6);
    }

    /// @dev Bob is long as much ETH as the short behind his Yield, so Yield pays his funding.
    function test_yieldCoversALongPosition() public {
        int256[3] memory totals = [int256(80e6), 40e6, -30e6];
        int256[3] memory costs = [int256(40e6), 40e6, 10e6];
        uint256 state = vm.snapshotState();
        for (uint256 i; i < 3; ++i) {
            address bob = makeAddr("gedho.bob");
            usdg.mint(address(this), 4000e6);
            lighter.deposit(bob, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 4000e6);
            lighter.processAll();
            uint48 long = lighter.addressToAccountIndex(bob);
            lighter.setInitialMargin(long, 1000);
            lighter.trade(long, false, vault.book().shortSize / 1e14, START_PRICE);
            int256 before = lighter.account(long).cash;

            _run(totals[i]);
            int256 paid = before - lighter.account(long).cash;
            assertApproxEqAbs(paid, totals[i], CENT, "paid on Lighter");
            (, int256 profit) = _result();
            assertApproxEqAbs(paid - profit, costs[i], CENT, "cost");
            vm.revertToState(state);
        }
    }

    function test_fundingInTheBoxPaysNegativeFundingFirst() public {
        _hour(_perEth(0.5e6));
        _hour(_perEth(-0.2e6));
        Book memory b = vault.book();
        assertApproxEqAbs(b.boxReceivable, 0.3e6, 5);
        assertEq(b.adjustment, 0);
        _hour(_perEth(-0.5e6));
        b = vault.book();
        assertEq(b.boxReceivable, 0);
        assertApproxEqAbs(b.adjustment, -0.2e6, 5);
        _assertResult(uint256(10_000e6 - 0.2e6), 0);
    }

    /// @dev Yield of a series that began after a loss does not repay the loss of the earlier one.
    function test_eachSeriesHasItsOwnStart() public {
        _hour(_perEth(-0.3e6));
        ReferenceSeries.Series memory later = _openSeries();
        _hour(_perEth(0.3e6));

        (, uint256 fix, uint256 yield) = series.values(vault.sharePrice(), vault.fundingIndex());
        assertApproxEqAbs(_usd(fix), 10_000e6, CENT, "Fix recovered");
        assertApproxEqAbs(_usd(yield), 0, 5, "Yield of the first");
        (,, yield) = later.values(vault.sharePrice(), vault.fundingIndex());
        assertApproxEqAbs(_usd(yield), 0.3e6, 100, "Yield of the second");
    }

    function test_fundingIsTakenIntoTheBox() public {
        _hour(_perEth(0.6e6));
        _hour(_perEth(0.6e6));
        uint256 amount = uint256(vault.book().boxReceivable);
        assertApproxEqAbs(amount, 1.2e6, 5);

        lighter.withdraw(account, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, uint64(amount));
        lighter.processAll();
        _hour(0); // executed at Lighter, not here yet
        lighter.finishWithdrawals(address(this));
        lighter.withdrawPendingBalance(address(this), P.LIGHTER_ASSET_USDG, uint128(amount));
        vault.receivedFunding(amount);
        assertEq(vault.book().boxCash, amount);
        assertEq(vault.book().boxReceivable, 0);
        (Report memory r,) = _read(ReportKind.Hourly, _fills());
        (, int256 cash,) = vault.simulate(r);
        assertEq(cash, r.cash, "to the last unit");
        _hour(0);
        _checkCash();
        _assertResult(10_000e6, 1.2e6);
    }

    /// @dev The money of the box is already here, so the box owes Lighter. Below 1 USDG the debt waits.
    function test_negativeFundingIsPaidFromMoneyInTheVault() public {
        for (uint256 i; i < 4; ++i) {
            _hour(_perEth(0.6e6));
        }
        uint256 amount = uint256(vault.book().boxReceivable);
        _withdraw(amount);
        vault.receivedFunding(amount);

        _hour(_perEth(-0.6e6));
        assertApproxEqAbs(vault.book().boxReceivable, -0.6e6, 5);
        assertEq(vault.book().adjustment, 0);
        assertEq(vault.depositedCollateral(), 0);
        _hour(_perEth(-0.6e6));
        _depositCollateral();
        lighter.processAll();
        assertEq(vault.book().boxReceivable, 0);
        assertApproxEqAbs(vault.book().boxCash, 1.2e6, 10);
        _hour(0);
        _checkCash();
        _checkBox();
        _assertResult(10_000e6, 1.2e6);
    }

    /// @dev 80 USD is 1.2% of the short, where the limit of 30 days begins. -200 USD is 3%.
    function test_whichTotalsFitTheLimits() public {
        assertEq(_held(40e6), 0);
        assertEq(_held(0), 0);
        assertEq(_held(-30e6), 0);
        assertEq(_held(79e6), 0);
        assertEq(_held(80e6), 1, "only the last hour");
        // A day until the approval, then 7 days without the limit, then 15 hours.
        assertEq(_held(-200e6), 4);
    }

    function _held(int256 total) private returns (uint256 held) {
        uint256 state = vm.snapshotState();
        held = _run(total);
        vm.revertToState(state);
    }
}
