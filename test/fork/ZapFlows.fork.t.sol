// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoZap} from "../../src/interfaces/IGedhoZap.sol";
import {IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {EntryPayout, Series, Status} from "../../src/types/GedhoTypes.sol";
import {ZapFork} from "./ZapFork.sol";

/// @notice The four instant flows, and the two steps of a series, in the live pools.
contract ZapFlowsForkTest is ZapFork {
    uint256 internal constant MAX_PRICE = 1.01e6;
    uint256 internal constant MIN_PRICE = 0.99e6;

    function setUp() public override {
        super.setUp();
        _sharePoolWith(10_000e6);
    }

    // ---------------------------------------------------------------- USDG to FV

    function test_buySharesInThePool() public {
        _usdg(alice, 1000e6);
        _approveZap(alice, USDG, 1000e6);
        vm.prank(alice);
        (uint256 shares, uint256 requestId) =
            zap.buyShares(1000e6, MAX_PRICE, 990e18, block.timestamp, _noPermit());
        assertEq(requestId, 0);
        assertEq(fv.balanceOf(alice), shares);
        assertGt(shares, 1000e18 * 0.99e6 / MAX_PRICE, "at most the limit and the fee");
        assertEq(USDG.balanceOf(alice), 0);
        _zapIsEmpty();
    }

    /// @dev The pool takes what it can up to the limit; the rest waits for a round in the name of the
    /// buyer.
    function test_buySharesQueuesTheRest() public {
        _usdg(alice, 30_000e6);
        _approveZap(alice, USDG, 30_000e6);
        vm.prank(alice);
        (uint256 shares, uint256 requestId) =
            zap.buyShares(30_000e6, MAX_PRICE, 0, block.timestamp, _noPermit());
        assertGt(shares, 0);
        assertGt(requestId, 0);
        uint256 queued = queue.entryRequest(requestId).usdg;
        assertGt(queued, 0);
        assertEq(queue.entryRequest(requestId).owner, alice);
        assertEq(uint8(queue.entryRequest(requestId).choice.payout), uint8(EntryPayout.Shares));
        assertEq(USDG.balanceOf(address(queue)), queued);
        assertEq(USDG.balanceOf(alice), 0);
        _zapIsEmpty();
    }

    /// @dev A rest below the smallest deposit, or one the queue refuses, comes back.
    function test_restComesBack() public {
        _usdg(alice, 20e6);
        _approveZap(alice, USDG, 20e6);
        vm.prank(alice);
        (uint256 shares, uint256 requestId) =
            zap.buyShares(20e6, 0, 0, block.timestamp, _noPermit());
        assertEq(shares, 0);
        assertEq(requestId, 0);
        assertEq(USDG.balanceOf(alice), 20e6);

        queue.setRefusing(true);
        _usdg(alice, 80e6);
        _approveZap(alice, USDG, 100e6);
        vm.prank(alice);
        (, requestId) = zap.buyShares(100e6, 0, 0, block.timestamp, _noPermit());
        assertEq(requestId, 0);
        assertEq(USDG.balanceOf(alice), 100e6);
        _zapIsEmpty();
    }

    /// @dev Less than the least amount from the pool fails the whole call, also when the rest could
    /// wait for a round.
    function test_leastAmountOfTheInstantBuy() public {
        _seriesWithPool(200e6);
        _usdg(alice, 30_000e6);
        _approveZap(alice, USDG, 30_000e6);
        vm.startPrank(alice);
        vm.expectPartialRevert(IGedhoZap.ReceivedTooLittle.selector);
        zap.buyShares(30_000e6, MAX_PRICE, 20_000e18, block.timestamp, _noPermit());
        vm.expectPartialRevert(IGedhoZap.ReceivedTooLittle.selector);
        zap.buyFixAndUsdg(30_000e6, MAX_PRICE, 20_000e18, 0.003e6, block.timestamp, _noPermit());
        vm.stopPrank();
    }

    function test_leastAmountOfTheInstantSale() public {
        Series memory s = _lockedIncome(1000e6);
        fv.mint(alice, 30_000e18);
        _approveZap(alice, IERC20(address(fv)), 30_000e18);
        vm.prank(alice);
        vm.expectPartialRevert(IGedhoZap.ReceivedTooLittle.selector);
        zap.sellShares(30_000e18, MIN_PRICE, 20_000e6, block.timestamp, _noPermit());

        uint256 fixAmount = IERC20(s.fix).balanceOf(alice) / 2;
        _usdg(alice, 10e6);
        _approveZap(alice, USDG, 10e6);
        _approveZap(alice, IERC20(s.fix), fixAmount);
        vm.prank(alice);
        vm.expectPartialRevert(IGedhoZap.ReceivedTooLittle.selector);
        zap.sellFix(fixAmount, 10e6, MIN_PRICE, 1000e6, block.timestamp, _noPermit(), _noPermit());
    }

    function test_deadline() public {
        vm.expectRevert(IGedhoZap.Expired.selector);
        zap.buyShares(1, MAX_PRICE, 0, block.timestamp - 1, _noPermit());
    }

    // ---------------------------------------------------------------- USDG to Fix and USDG

    function test_buyFixAndUsdg() public {
        Series memory s = _seriesWithPool(200e6);
        _usdg(alice, 1000e6);
        _approveZap(alice, USDG, 1000e6);
        vm.prank(alice);
        (uint256 packsOut, uint256 usdgOut, uint256 requestId) =
            zap.buyFixAndUsdg(1000e6, MAX_PRICE, 0, 0.0035e6, block.timestamp, _noPermit());
        assertEq(requestId, 0);
        assertGt(packsOut, 990e18);
        assertEq(IERC20(s.fix).balanceOf(alice), packsOut);
        assertEq(IERC20(s.yield).balanceOf(alice), 0);
        assertEq(USDG.balanceOf(alice), usdgOut);
        assertGe(usdgOut, packsOut * 0.0035e6 / 1e18);
        assertLt(fv.balanceOf(alice), 1e18 * 1e18 / fv.sharePrice() / 1e18 + 1, "below one pack");
        _zapIsEmpty();
    }

    /// @dev Above the price of the pool nothing sells: the buyer keeps Fix and Yield.
    function test_buyFixAndUsdgAboveThePool() public {
        Series memory s = _seriesWithPool(200e6);
        _usdg(alice, 1000e6);
        _approveZap(alice, USDG, 1000e6);
        vm.prank(alice);
        (uint256 packsOut, uint256 usdgOut,) =
            zap.buyFixAndUsdg(1000e6, MAX_PRICE, 0, 0.0041e6, block.timestamp, _noPermit());
        assertEq(usdgOut, 0);
        assertEq(IERC20(s.yield).balanceOf(alice), packsOut);
        assertEq(IERC20(s.fix).balanceOf(alice), packsOut);
        _zapIsEmpty();
    }

    /// @dev A series past its end takes no deposit for Fix + USDG, even when the pool fills nothing.
    function test_buyFixAndUsdgAfterTheEnd() public {
        _seriesWithPool(200e6);
        vm.warp(packs.seriesInfo(1).maturity);
        _usdg(alice, 100e6);
        _approveZap(alice, USDG, 100e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.SeriesEnded.selector, 1));
        zap.buyFixAndUsdg(100e6, 0, 0, 0.003e6, block.timestamp, _noPermit());
    }

    /// @dev Fix that reached the zap outside a call goes to the next caller with the rest.
    function test_strayFixGoesToTheCaller() public {
        Series memory s = _lockedIncome(1000e6);
        vm.prank(alice);
        IERC20(s.fix).transfer(address(zap), 1e18);
        _usdg(alice, 100e6);
        _approveZap(alice, USDG, 100e6);
        vm.prank(alice);
        zap.buyFixAndUsdg(100e6, MAX_PRICE, 0, 0.003e6, block.timestamp, _noPermit());
        _zapIsEmpty();
    }

    /// @dev The Yield sells down to the least price after the fee of the pool; the rest comes back as
    /// Yield, so nobody can take it below that price. A small position of the team makes the price fall
    /// past the limit; it starts one tick spacing, about 2%, below $0.0040.
    function test_yieldSaleStopsAtTheLeastPrice() public {
        Series memory s = _seriesWithPool(20e6);
        _usdg(alice, 2000e6);
        _approveZap(alice, USDG, 2000e6);
        vm.prank(alice);
        (uint256 packsOut, uint256 usdgOut,) =
            zap.buyFixAndUsdg(2000e6, MAX_PRICE, 0, 0.0037e6, block.timestamp, _noPermit());
        uint256 yieldLeft = IERC20(s.yield).balanceOf(alice);
        assertGt(usdgOut, 0, "a part sells");
        assertGt(yieldLeft, 0, "the rest stays Yield");
        assertGe(usdgOut * 1e18, (packsOut - yieldLeft) * 0.0037e6, "never below the price");
        _zapIsEmpty();
    }

    function test_buyFixAndUsdgNeedsALeastPrice() public {
        _seriesWithPool(200e6);
        vm.expectRevert(IGedhoZap.NoLeastPrice.selector);
        zap.buyFixAndUsdg(100e6, MAX_PRICE, 0, 0, block.timestamp, _noPermit());
    }

    function test_buyFixAndUsdgInAWindDown() public {
        _seriesWithPool(200e6);
        fv.setBaseStatus(Status.WindDown);
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.SeriesEnded.selector, 1));
        zap.buyFixAndUsdg(100e6, MAX_PRICE, 0, 0.003e6, block.timestamp, _noPermit());
    }

    /// @dev The rest asks to enter with the same choice.
    function test_buyFixAndUsdgQueuesTheChoice() public {
        _seriesWithPool(200e6);
        _usdg(alice, 30_000e6);
        _approveZap(alice, USDG, 30_000e6);
        vm.prank(alice);
        (,, uint256 requestId) =
            zap.buyFixAndUsdg(30_000e6, MAX_PRICE, 0, 0.003e6, block.timestamp, _noPermit());
        assertGt(requestId, 0);
        assertEq(uint8(queue.entryRequest(requestId).choice.payout), uint8(EntryPayout.FixAndUsdg));
        assertEq(queue.entryRequest(requestId).choice.seriesId, packs.currentSeries());
        assertEq(queue.entryRequest(requestId).choice.minYieldPrice, 0.003e6);
        _zapIsEmpty();
    }

    // ---------------------------------------------------------------- FV to USDG

    function test_sellShares() public {
        fv.mint(alice, 1000e18);
        _approveZap(alice, IERC20(address(fv)), 1000e18);
        vm.prank(alice);
        (uint256 usdgOut, uint256 requestId) =
            zap.sellShares(1000e18, MIN_PRICE, 0, block.timestamp, _noPermit());
        assertEq(requestId, 0);
        assertEq(USDG.balanceOf(alice), usdgOut);
        assertGt(usdgOut, 1000e6 * MIN_PRICE / 1e6 * 0.999e6 / 1e6);
        _zapIsEmpty();
    }

    function test_sellSharesQueuesTheRest() public {
        fv.mint(alice, 30_000e18);
        _approveZap(alice, IERC20(address(fv)), 30_000e18);
        vm.prank(alice);
        (uint256 usdgOut, uint256 requestId) =
            zap.sellShares(30_000e18, MIN_PRICE, 0, block.timestamp, _noPermit());
        assertGt(usdgOut, 0);
        assertGt(queue.exitShares(requestId), 0);
        assertEq(queue.entryRequest(requestId).owner, alice);
        assertEq(fv.balanceOf(alice), 0);
        _zapIsEmpty();
    }

    /// @dev A sale goes on when the queue refuses the rest: it comes back.
    function test_sellWhenTheQueueRefuses() public {
        queue.setRefusing(true);
        fv.mint(alice, 30_000e18);
        _approveZap(alice, IERC20(address(fv)), 30_000e18);
        vm.prank(alice);
        (uint256 usdgOut, uint256 requestId) =
            zap.sellShares(30_000e18, MIN_PRICE, 0, block.timestamp, _noPermit());
        assertGt(usdgOut, 0);
        assertEq(requestId, 0);
        assertGt(fv.balanceOf(alice), 0);
        _zapIsEmpty();
    }

    // ---------------------------------------------------------------- Fix to USDG

    /// @dev The Yield pool holds only the Yield sold into it, so half of the Fix is sold.
    function test_sellFix() public {
        Series memory s = _lockedIncome(1000e6);
        uint256 fixAmount = IERC20(s.fix).balanceOf(alice) / 2;
        _usdg(alice, 10e6);
        _approveZap(alice, USDG, 10e6);
        _approveZap(alice, IERC20(s.fix), fixAmount);
        uint256 before = USDG.balanceOf(alice);
        vm.prank(alice);
        (uint256 cost, uint256 usdgOut, uint256 requestId) =
            zap.sellFix(fixAmount, 10e6, MIN_PRICE, 0, block.timestamp, _noPermit(), _noPermit());
        assertEq(requestId, 0);
        assertGt(cost, 0);
        assertEq(USDG.balanceOf(alice), before - cost + usdgOut);
        assertEq(IERC20(s.fix).balanceOf(alice), fixAmount);
        _zapIsEmpty();
    }

    // ---------------------------------------------------------------- funding

    /// @dev Buying before an hour of funding at its limit and selling after it always loses: the pool
    /// takes its fee twice, and the funding is at most the limit on two thirds of the value.
    function test_rideOnFundingLoses() public {
        IUniswapV3Pool pool = IUniswapV3Pool(zap.sharePool());
        uint256 start = _priceIn(pool, address(fv));
        _usdg(alice, 1000e6);
        _approveZap(alice, USDG, 1000e6);
        vm.prank(alice);
        (uint256 shares,) = zap.buyShares(1000e6, MAX_PRICE, 0, block.timestamp, _noPermit());

        // Others bring the pool to the value of FV after the funding.
        uint256 rise = uint256(market.terms().fundingLimitHour) * 2 / 3;
        uint256 worth = start + start * rise / 1e18;
        address other = makeAddr("gedho.other");
        _usdg(other, 5000e6);
        _approveZap(other, USDG, 5000e6);
        vm.prank(other);
        zap.buyShares(5000e6, worth, 0, block.timestamp, _noPermit());

        _approveZap(alice, IERC20(address(fv)), shares);
        vm.prank(alice);
        (uint256 usdgBack, uint256 requestId) =
            zap.sellShares(shares, 0, 0, block.timestamp, _noPermit());
        assertEq(requestId, 0);
        assertLt(usdgBack, 1000e6, "the ride loses");
    }

    // ---------------------------------------------------------------- helpers

    function _lockedIncome(uint256 usdg) private returns (Series memory s) {
        s = _seriesWithPool(200e6);
        _usdg(alice, usdg);
        _approveZap(alice, USDG, usdg);
        vm.prank(alice);
        zap.buyFixAndUsdg(usdg, MAX_PRICE, 0, 0.003e6, block.timestamp, _noPermit());
    }
}
