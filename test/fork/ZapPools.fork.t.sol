// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoZap} from "../../src/interfaces/IGedhoZap.sol";
import {IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {ZapFork} from "./ZapFork.sol";

/// @notice The FV pool and the Yield pools in the live factory of Uniswap v3.
contract ZapPoolsForkTest is ZapFork {
    function test_feeTiersExist() public view {
        (bool ok, bytes memory spacing) = address(FACTORY)
            .staticcall(abi.encodeWithSignature("feeAmountTickSpacing(uint24)", P.SHARE_POOL_FEE));
        assertTrue(ok);
        assertEq(abi.decode(spacing, (int24)), 10);
        (ok, spacing) = address(FACTORY)
            .staticcall(abi.encodeWithSignature("feeAmountTickSpacing(uint24)", P.YIELD_POOL_FEE));
        assertEq(abi.decode(spacing, (int24)), 200);
    }

    function test_sharePoolStartsAtTheSharePrice() public {
        fv.setSharePrice(1.0042e18);
        vm.expectEmit(false, false, false, false, address(zap));
        emit IGedhoZap.SharePoolCreated(address(0));
        IUniswapV3Pool pool = IUniswapV3Pool(zap.createSharePool());
        assertEq(zap.sharePool(), address(pool));
        assertEq(FACTORY.getPool(address(fv), address(USDG), P.SHARE_POOL_FEE), address(pool));
        assertApproxEqRel(_priceIn(pool, address(fv)), 1.0042e6, 1e12);

        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.PoolExists.selector, address(pool)));
        zap.createSharePool();
    }

    /// @dev Someone created the pool first at another price, without liquidity. It moves, both up and
    /// down.
    function test_poolOfAnotherMovesToTheStart() public {
        _poolOfAnother(address(fv), P.SHARE_POOL_FEE, 3e6);
        IUniswapV3Pool pool = IUniswapV3Pool(zap.createSharePool());
        assertApproxEqRel(_priceIn(pool, address(fv)), 1e6, 1e12);

        packs.open(1e18, uint64(block.timestamp + 30 days));
        Series memory s = packs.seriesInfo(1);
        _poolOfAnother(s.yield, P.YIELD_POOL_FEE, 0.0001e6);
        pool = IUniswapV3Pool(zap.createPool(1));
        assertApproxEqAbs(_priceIn(pool, s.yield), 0.004e6, 1);
    }

    /// @dev A pool with liquidity stays at its price; anyone can trade it back.
    function test_poolWithLiquidityIsTakenAsItIs() public {
        IUniswapV3Pool pool = _poolOfAnother(address(fv), P.SHARE_POOL_FEE, 1.5e6);
        _addLiquidity(address(fv), P.SHARE_POOL_FEE, 1.4e6, 1.6e6, 100e18, 100e6);
        uint256 price = _priceIn(pool, address(fv));
        assertEq(zap.createSharePool(), address(pool));
        assertEq(_priceIn(pool, address(fv)), price);
    }

    /// @dev Liquidity of others between the two prices would have to be paid: the pool stays.
    function test_liquidityOnTheWayIsTakenAsItIs() public {
        IUniswapV3Pool pool = _poolOfAnother(address(fv), P.SHARE_POOL_FEE, 1.5e6);
        _addLiquidity(address(fv), P.SHARE_POOL_FEE, 1.1e6, 1.2e6, 100e18, 100e6);
        assertEq(pool.liquidity(), 0, "out of range");
        uint256 price = _priceIn(pool, address(fv));
        zap.createSharePool();
        assertEq(_priceIn(pool, address(fv)), price);
    }

    /// @dev A pool that someone set to the lowest or highest price is moved all the way back.
    function test_poolAtTheEdgeMovesToTheStart() public {
        IUniswapV3Pool pool =
            IUniswapV3Pool(FACTORY.createPool(address(fv), address(USDG), P.SHARE_POOL_FEE));
        pool.initialize(SqrtPrice.MIN);
        zap.createSharePool();
        assertApproxEqRel(_priceIn(pool, address(fv)), 1e6, 1e12);
    }

    function test_noPoolBeforeTheShareHasAPrice() public {
        fv.setSharePrice(0);
        vm.expectRevert(IGedhoZap.NoSharePrice.selector);
        zap.createSharePool();
    }

    /// @dev A caller cannot record a pool at a wrong price by sending too little gas for the move.
    function test_tooLittleGasFails() public {
        IUniswapV3Pool pool =
            IUniswapV3Pool(FACTORY.createPool(address(fv), address(USDG), P.SHARE_POOL_FEE));
        pool.initialize(SqrtPrice.MIN);
        vm.expectRevert(IGedhoZap.GasTooLow.selector);
        zap.createSharePool{gas: 1_000_000}();
        assertEq(zap.sharePool(), address(0));
    }

    /// @dev The Yield pool of a series, and the USDG of the team on one side of it.
    function test_yieldPoolWithTheUsdgOfTheTeam() public {
        Series memory s = _seriesWithPool(200e6);
        IUniswapV3Pool pool = IUniswapV3Pool(zap.poolOf(1));
        assertEq(FACTORY.getPool(s.yield, address(USDG), P.YIELD_POOL_FEE), address(pool));
        assertApproxEqAbs(_priceIn(pool, s.yield), 0.004e6, 1);
        assertApproxEqAbs(USDG.balanceOf(address(pool)), 200e6, 1);
        assertEq(IERC20(s.yield).balanceOf(address(pool)), 0, "USDG only");

        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.PoolExists.selector, address(pool)));
        zap.createPool(1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.UnknownSeries.selector, 2));
        zap.createPool(2);
    }

    /// @dev Without a pool, or with one that has no liquidity, everything waits for a round.
    function test_emptyPoolQueuesEverything() public {
        _usdg(alice, 200e6);
        _approveZap(alice, USDG, 200e6);
        vm.prank(alice);
        (uint256 shares, uint256 requestId) =
            zap.buyShares(100e6, 1.01e6, 0, block.timestamp, _noPermit());
        assertEq(shares, 0);
        assertEq(queue.entryRequest(requestId).usdg, 100e6);

        zap.createSharePool();
        vm.prank(alice);
        (shares, requestId) = zap.buyShares(100e6, 1.01e6, 0, block.timestamp, _noPermit());
        assertEq(shares, 0);
        assertEq(queue.entryRequest(requestId).usdg, 100e6);
        _zapIsEmpty();
    }

    /// @dev A pool created and priced by someone else, at `usdg` for 1e18 of `token`.
    function _poolOfAnother(address token, uint24 fee, uint256 usdg)
        private
        returns (IUniswapV3Pool pool)
    {
        pool = IUniswapV3Pool(FACTORY.createPool(token, address(USDG), fee));
        pool.initialize(SqrtPrice.at(token, address(USDG), usdg, 1e18));
    }
}
