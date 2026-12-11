// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {EntryChoice, EntryPayout, Series} from "../../src/types/GedhoTypes.sol";
import {MockFactory} from "../mocks/MockFactory.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice The choice of an entry is carried out by anyone, and its result always goes to the owner.
contract QueueChoiceTest is QueueSetup {
    /// @dev $0.0035 for one Yield, 8 decimals.
    uint256 internal constant YIELD_USD = 0.0035e8;
    uint256 internal constant DEPOSIT = 1000e6;

    address internal bot = makeAddr("gedho.bot");
    Series internal s;
    MockPool internal yieldPool;

    function setUp() public override {
        super.setUp();
        seriesInfo.openPacks(
            address(vault), uint64(block.timestamp + 30 days), 1e36 / vault.sharePrice()
        );
        s = seriesInfo.seriesInfo(1);
    }

    function test_fixAndYieldGoesToTheOwner() public {
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndYield, 1, 0));
        _finalRound();
        (uint256 due,,,) = q.previewEntry(1);
        uint256 packs = _packs(due);
        uint256 rest = due - Math.mulDiv(s.sharesPerPack, packs, 1e18, Math.Rounding.Ceil);

        vm.expectEmit(address(q));
        emit IGedhoQueue.EntryFulfilled(1, alice, EntryPayout.FixAndYield, rest, packs, 0);
        vm.prank(bot);
        (EntryPayout payout, uint256 shares, uint256 packsOut, uint256 usdgOut) = q.fulfillEntry(1);

        assertEq(uint8(payout), uint8(EntryPayout.FixAndYield));
        assertEq(shares, rest);
        assertEq(packsOut, packs);
        assertEq(usdgOut, 0);
        assertGt(packs, 0);
        assertEq(IERC20(s.fix).balanceOf(alice), packs);
        assertEq(IERC20(s.yield).balanceOf(alice), packs);
        assertEq(vault.balanceOf(alice), rest);
        assertLe(rest, s.sharesPerPack / 1e18 + 1, "less than one pack is left");
        assertEq(vault.balanceOf(bot) + IERC20(s.fix).balanceOf(bot), 0);
        _nothingStays();
    }

    function test_fixAndUsdgSellsTheYield() public {
        _addYieldPool(1e24);
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));
        _finalRound();

        vm.prank(bot);
        (EntryPayout payout,, uint256 packs, uint256 usdgOut) = q.fulfillEntry(1);

        assertEq(uint8(payout), uint8(EntryPayout.FixAndUsdg));
        assertEq(IERC20(s.fix).balanceOf(alice), packs);
        assertEq(IERC20(s.yield).balanceOf(alice), 0);
        assertEq(usdg.balanceOf(alice), usdgOut);
        assertGe(usdgOut, Math.mulDiv(packs, 0.003e6, 1e18), "at least the price of the owner");
        assertEq(usdg.balanceOf(bot), 0);
        _nothingStays();
    }

    /// @dev Below the least price of the owner, and without a pool, the owner gets Fix and Yield.
    function test_yieldStaysWhenTheSaleGivesTooLittle() public {
        _addYieldPool(1e24);
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.004e6));
        _finalRound();
        (EntryPayout payout,, uint256 packs, uint256 usdgOut) = q.fulfillEntry(1);
        assertEq(uint8(payout), uint8(EntryPayout.FixAndYield));
        assertEq(usdgOut, 0);
        assertEq(IERC20(s.yield).balanceOf(alice), packs);
        assertEq(IERC20(s.fix).balanceOf(alice), packs);
        _nothingStays();
    }

    function test_yieldStaysWithoutAPool() public {
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));
        _finalRound();
        (EntryPayout payout,, uint256 packs,) = q.fulfillEntry(1);
        assertEq(uint8(payout), uint8(EntryPayout.FixAndYield));
        assertEq(IERC20(s.yield).balanceOf(alice), packs);
        _nothingStays();
    }

    /// @dev The sale stops where a Yield would pay less than the price of the owner after the fee of
    /// the pool. What does not sell stays Yield of the owner, so nobody can buy it below that price.
    function test_saleStopsAtThePriceOfTheOwner() public {
        _addYieldPool(1e14);
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));
        _finalRound();
        (EntryPayout payout,, uint256 packs, uint256 usdgOut) = q.fulfillEntry(1);
        uint256 yieldLeft = IERC20(s.yield).balanceOf(alice);
        assertEq(uint8(payout), uint8(EntryPayout.FixAndUsdg));
        assertGt(usdgOut, 0, "a part sells");
        assertGt(yieldLeft, 0, "the rest stays Yield");
        assertGe(usdgOut * 1e18, (packs - yieldLeft) * 0.003e6, "never below the price");
        _nothingStays();
    }

    /// @dev A least price no sale can reach keeps the Yield with the owner.
    function test_unreachableLeastPriceKeepsTheYield() public {
        _addYieldPool(1e24);
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, type(uint256).max));
        _finalRound();
        (EntryPayout payout,, uint256 packs,) = q.fulfillEntry(1);
        assertEq(uint8(payout), uint8(EntryPayout.FixAndYield));
        assertEq(IERC20(s.yield).balanceOf(alice), packs);
        _nothingStays();
    }

    /// @dev Without a least price anyone could take the Yield for nothing.
    function test_fixAndUsdgNeedsALeastPrice() public {
        usdg.mint(alice, DEPOSIT);
        vm.startPrank(alice);
        usdg.approve(address(q), DEPOSIT);
        vm.expectRevert(IGedhoQueue.BadChoice.selector);
        q.requestEntry(DEPOSIT, 0, alice, EntryChoice(EntryPayout.FixAndUsdg, 1, 0));
        vm.stopPrank();
    }

    /// @dev The sale always gets the same gas: a caller cannot make it fail and pay Fix and Yield.
    function test_tooLittleGasFails() public {
        _addYieldPool(1e24);
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));
        _finalRound();
        vm.expectRevert(IGedhoQueue.GasTooLow.selector);
        q.fulfillEntry{gas: 1_000_000}(1);
        assertFalse(q.entryRequest(1).sharesPaid);
        (EntryPayout payout,,,) = q.fulfillEntry{gas: 3_000_000}(1);
        assertEq(uint8(payout), uint8(EntryPayout.FixAndUsdg));
    }

    /// @dev A series that ended, or another one, no longer splits: the owner gets FV.
    function test_sharesWhenTheSeriesEnded() public {
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));
        _request(bob, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndYield, 2, 0));
        _finalRound();
        (uint256 due,,,) = q.previewEntry(2);
        (EntryPayout payout, uint256 shares, uint256 packs,) = q.fulfillEntry(2);
        assertEq(uint8(payout), uint8(EntryPayout.Shares));
        assertEq(shares, due);
        assertEq(packs, 0);
        assertEq(vault.balanceOf(bob), due);

        vm.warp(s.maturity);
        (due,,,) = q.previewEntry(1);
        (payout, shares,,) = q.fulfillEntry(1);
        assertEq(uint8(payout), uint8(EntryPayout.Shares));
        assertEq(vault.balanceOf(alice), due);
        assertEq(IERC20(s.fix).totalSupply(), 0);
    }

    function test_onlyAfterTheFinalAndOnce() public {
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndYield, 1, 0));
        _request(bob, DEPOSIT, 0, _shares());
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NothingToClaim.selector, 1));
        q.fulfillEntry(1);
        _finalRound();
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.NoChoice.selector, 2));
        q.fulfillEntry(2);
        q.fulfillEntry(1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.fulfillEntry(1);
    }

    /// @dev The owner may take FV first. Nothing is left to carry out then.
    function test_ownerTookTheShares() public {
        _request(alice, DEPOSIT, 0, EntryChoice(EntryPayout.FixAndYield, 1, 0));
        _finalRound();
        vm.prank(alice);
        (uint256 shares,,) = q.claimEntry(1);
        assertGt(shares, 0);
        vm.expectRevert(abi.encodeWithSelector(IGedhoQueue.RequestClosed.selector, 1));
        q.fulfillEntry(1);
    }

    // ---------------------------------------------------------------- helpers

    function _packs(uint256 shares) private view returns (uint256) {
        return Math.mulDiv(shares, 1e18, s.sharesPerPack);
    }

    function _addYieldPool(uint128 liquidity) private {
        yieldPool = new MockPool(s.yield, address(usdg), P.YIELD_POOL_FEE, YIELD_USD, liquidity);
        usdg.mint(address(yieldPool), 1e12);
        router.addPool(yieldPool);
        MockFactory(router.factory()).addPool(yieldPool);
    }

    /// @dev The queue keeps no Fix, no Yield, and no allowance for the router or the series.
    function _nothingStays() private view {
        assertEq(IERC20(s.fix).balanceOf(address(q)), 0);
        assertEq(IERC20(s.yield).balanceOf(address(q)), 0);
        assertEq(IERC20(s.yield).allowance(address(q), address(router)), 0);
        assertEq(vault.allowance(address(q), address(seriesInfo)), 0);
    }
}
