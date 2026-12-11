// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MockPool} from "../../mocks/MockPool.sol";
import {MockSwapRouter} from "../../mocks/MockSwapRouter.sol";
import {MockToken} from "../../mocks/MockToken.sol";
import {TickPrice} from "../../mocks/TickPrice.sol";

contract MockPoolTest is Test {
    uint24 internal constant FEE = 100;
    uint128 internal constant DEEP = 1e18;
    address internal constant LOW = address(0x1001);
    address internal constant HIGH = address(type(uint160).max - 1);

    MockToken internal usdg;
    MockToken internal weth;
    MockPool internal pool;
    MockSwapRouter internal router;

    function setUp() public {
        vm.warp(1_796_000_400);
        weth = new MockToken("WETH", 18);
        router = new MockSwapRouter();
        _create(HIGH);
    }

    function _create(address usdgAt) private {
        deployCodeTo("MockToken.sol:MockToken", abi.encode("USDG", uint8(6)), usdgAt);
        usdg = MockToken(usdgAt);
        pool = new MockPool(address(weth), address(usdg), FEE, 1600e8, DEEP);
        router.addPool(pool);
        usdg.mint(address(pool), 1e15);
        weth.mint(address(pool), 1e30);
        usdg.mint(address(this), 1_000_000e6);
        weth.mint(address(this), 1000e18);
        usdg.approve(address(router), type(uint256).max);
        weth.approve(address(router), type(uint256).max);
    }

    function _swap(MockToken from, MockToken to, uint256 amount, uint256 minimum, uint160 limit)
        private
        returns (uint256)
    {
        return router.exactInputSingle(
            MockSwapRouter.ExactInputSingleParams(
                address(from), address(to), FEE, address(this), amount, minimum, limit
            )
        );
    }

    function _average(uint32 window) private view returns (int24) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = window;
        (int56[] memory c,) = pool.observe(ago);
        return int24((c[1] - c[0]) / int56(uint56(window)));
    }

    /// @dev Price and tick of the WETH/USDG pool on Robinhood Chain.
    function test_tickOfALivePool() public pure {
        uint160 sqrtPrice = 3_240_589_087_318_603_772_685_561;
        assertEq(TickPrice.tickAt(sqrtPrice), -202_097);
        assertEq(TickPrice.usdOf(sqrtPrice, true), 1672.97234863e8);
    }

    function testFuzz_tickIsTheOneBelowThePrice(uint256 usd, bool usdgIsToken1) public pure {
        usd = bound(usd, 1000, 100_000e8);
        uint160 sqrtPrice = TickPrice.sqrtOf(usd, usdgIsToken1);
        int24 tick = TickPrice.tickAt(sqrtPrice);
        assertLe(TickPrice.sqrtAt(tick), sqrtPrice);
        assertGt(TickPrice.sqrtAt(tick + 1), sqrtPrice);
        assertApproxEqRel(TickPrice.usdOf(sqrtPrice, usdgIsToken1), usd, 0.002e18);
    }

    function test_signaturesOfUniswap() public view {
        assertEq(MockSwapRouter.exactInputSingle.selector, bytes4(0x04e45aaf));
        assertEq(MockPool.swap.selector, bytes4(0x128acb08));
        assertEq(MockPool.slot0.selector, bytes4(0x3850c7bd));
        assertEq(MockPool.observe.selector, bytes4(0x883bdbfd));
        assertEq(pool.liquidity.selector, bytes4(0x1a686502));
        assertEq(MockSwapRouter.uniswapV3SwapCallback.selector, bytes4(0xfa461e33));
    }

    /// @dev Runs a test with USDG as token1, then as token0.
    modifier bothOrders() {
        uint256 state = vm.snapshotState();
        assertEq(pool.token1(), address(usdg));
        _;
        vm.revertToState(state);
        _create(LOW);
        assertEq(pool.token0(), address(usdg));
        _;
    }

    function test_sellEth() public bothOrders {
        uint256 out = _swap(weth, usdg, 1e18, 0, 0);
        assertApproxEqRel(out, 1600e6, 0.001e18);
        assertLt(out, 1600e6, "fee and price impact");
    }

    function test_buyEth() public bothOrders {
        uint256 out = _swap(usdg, weth, 1600e6, 0, 0);
        assertApproxEqRel(out, 1e18, 0.001e18);
        assertLt(out, 1e18);
    }

    function test_sellingLowersThePrice() public bothOrders {
        _swap(weth, usdg, 10e18, 0, 0);
        assertLt(pool.price(), 1600e8);
    }

    function test_buyingRaisesThePrice() public bothOrders {
        _swap(usdg, weth, 16_000e6, 0, 0);
        assertGt(pool.price(), 1600e8);
    }

    function test_shallowPoolGivesABadPrice() public bothOrders {
        pool.setLiquidity(1e15);
        uint256 out = _swap(weth, usdg, 1e18, 0, 0);
        assertLt(out, 1600e6 * 985 / 1000, "worse than 1.5%");
    }

    function test_minimumIsKept() public bothOrders {
        vm.expectRevert("Too little received");
        _swap(weth, usdg, 1e18, 1600e6, 0);
    }

    function test_limitStopsTheSwap() public bothOrders {
        pool.setLiquidity(1e15);
        uint160 limit = TickPrice.sqrtOf(1580e8, pool.token1() == address(usdg));
        uint256 before = weth.balanceOf(address(this));
        uint256 out = _swap(weth, usdg, 100e18, 0, limit);
        uint256 paid = before - weth.balanceOf(address(this));
        assertLt(paid, 100e18);
        assertApproxEqRel(pool.price(), 1580e8, 1e12);
        assertApproxEqRel(out * 1e18 / paid, 1590e6, 0.001e18, "average of both prices");
    }

    function test_limitOnTheWrongSideFails() public bothOrders {
        uint160 limit = TickPrice.sqrtOf(1700e8, pool.token1() == address(usdg));
        vm.expectRevert(bytes("SPL"));
        _swap(weth, usdg, 1e18, 0, limit);
    }

    /// @dev The pool itself moves its price for nothing, the router refuses that.
    function test_emptyPool() public bothOrders {
        pool.setLiquidity(0);
        bool zeroForOne = pool.token0() == address(weth);
        uint160 limit = TickPrice.sqrtOf(1500e8, pool.token1() == address(usdg));
        vm.expectRevert("no swap");
        _swap(weth, usdg, 1e18, 0, limit);
        assertApproxEqRel(pool.price(), 1600e8, 1e12);
        (int256 amount0, int256 amount1) = pool.swap(address(this), zeroForOne, 1e18, limit, "");
        assertEq(amount0, 0);
        assertEq(amount1, 0);
        assertApproxEqRel(pool.price(), 1500e8, 1e12);
    }

    function uniswapV3SwapCallback(int256, int256, bytes calldata) external {}

    function test_swapsCanFail() public {
        pool.setFailing(true);
        vm.expectRevert("failing");
        _swap(weth, usdg, 1e18, 0, 0);
    }

    function test_roundTripLosesTheFee() public bothOrders {
        uint256 out = _swap(weth, usdg, 1e18, 0, 0);
        assertApproxEqRel(_swap(usdg, weth, out, 0, 0), 1e18 * 9998 / 10_000, 1e13);
    }

    function test_averageFollowsThePriceSlowly() public bothOrders {
        int24 before = _average(600);
        pool.setPrice(1760e8);
        assertEq(_average(600), before, "nothing yet");
        (, int24 target,,,,,) = pool.slot0();
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertApproxEqAbs(_average(600), (before + target) / 2, 1);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertEq(_average(600), target);
    }

    function test_historyHasAnEnd() public {
        uint32[] memory ago = new uint32[](1);
        ago[0] = 1 hours + 1;
        vm.expectRevert(bytes("OLD"));
        pool.observe(ago);
    }

    function test_onlyAPoolCanAskTheRouterForMoney() public {
        MockPool other = new MockPool(address(weth), address(usdg), 500, 1600e8, DEEP);
        vm.prank(address(other));
        vm.expectRevert(bytes("pool"));
        router.uniswapV3SwapCallback(1, -1, abi.encode(address(weth), address(this)));
    }
}
