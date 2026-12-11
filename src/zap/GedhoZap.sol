// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IGedhoZap} from "../interfaces/IGedhoZap.sol";
import {
    ISwapRouter02,
    IUniswapV3Factory,
    IUniswapV3Periphery,
    IUniswapV3Pool,
    IUniswapV3SwapCallback
} from "../interfaces/IUniswapV3.sol";
import {PackMath} from "../libraries/PackMath.sol";
import {SqrtPrice} from "../libraries/SqrtPrice.sol";
import {EntryChoice, EntryPayout, EntryRequest, Series, Status} from "../types/GedhoTypes.sol";

/// @notice Steps of a user in one transaction, with the money of the caller only.
contract GedhoZap is IGedhoZap, IUniswapV3SwapCallback, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    IGedhoVault internal immutable VAULT;
    IGedhoQueue internal immutable QUEUE;
    IGedhoSeries internal immutable SERIES;
    IERC20 internal immutable USDG;
    IERC20 internal immutable SHARES;
    address internal immutable SWAP_ROUTER;
    IUniswapV3Factory internal immutable POOL_FACTORY;
    uint256 internal immutable MIN_DEPOSIT;
    uint256 internal immutable YIELD_START_PRICE;

    mapping(uint256 seriesId => address) private _pools;
    address private _sharePool;
    /// @dev The pool that is being moved to its start price, the only one that may call back.
    address private transient _moving;

    constructor(
        IGedhoMarket market,
        IGedhoVault vault_,
        IGedhoQueue queue,
        IGedhoSeries series,
        address swapRouter,
        address poolFactory
    ) {
        VAULT = vault_;
        QUEUE = queue;
        SERIES = series;
        USDG = IERC20(market.usdg());
        SHARES = IERC20(address(vault_));
        SWAP_ROUTER = swapRouter;
        POOL_FACTORY = IUniswapV3Factory(poolFactory);
        MIN_DEPOSIT = market.terms().minDeposit;
        YIELD_START_PRICE = market.terms().yieldPoolStartPrice;
        if (IUniswapV3Periphery(swapRouter).factory() != poolFactory) revert WrongRouter();
    }

    modifier before(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    // ---------------------------------------------------------------- instant

    function buyShares(
        uint256 usdg,
        uint256 maxPrice,
        uint256 minShares,
        uint256 deadline,
        Permit calldata usdgPermit
    ) external override nonReentrant before(deadline) returns (uint256 shares, uint256 requestId) {
        _pull(USDG, usdg, usdgPermit);
        EntryChoice memory choice;
        (shares, requestId) = _buy(usdg, maxPrice, minShares, choice);
        _returnAll(SHARES);
        _returnAll(USDG);
    }

    function buyFixAndUsdg(
        uint256 usdg,
        uint256 maxPrice,
        uint256 minPacks,
        uint256 minYieldPrice,
        uint256 deadline,
        Permit calldata usdgPermit
    )
        external
        override
        nonReentrant
        before(deadline)
        returns (uint256 packs, uint256 usdgOut, uint256 requestId)
    {
        if (minYieldPrice == 0) revert NoLeastPrice();
        uint256 seriesId = SERIES.currentSeries();
        Series memory s = SERIES.seriesInfo(seriesId);
        if (s.yield == address(0)) revert UnknownSeries(seriesId);
        if (block.timestamp >= s.maturity || VAULT.baseStatus() == Status.WindDown) {
            revert SeriesEnded(seriesId);
        }
        _pull(USDG, usdg, usdgPermit);
        uint256 shares;
        (shares, requestId) =
            _buy(usdg, maxPrice, 0, EntryChoice(EntryPayout.FixAndUsdg, seriesId, minYieldPrice));
        packs = PackMath.packsIn(shares, s.sharesPerPack);
        if (packs < minPacks) revert ReceivedTooLittle(packs, minPacks);
        if (packs != 0) {
            uint160 limit =
                SqrtPrice.forSale(s.yield, address(USDG), minYieldPrice, P.YIELD_POOL_FEE);
            usdgOut = _split(seriesId, s, packs, limit, 0);
        }
        _returnAll(SHARES);
        _returnAll(USDG);
    }

    function sellShares(
        uint256 shares,
        uint256 minPrice,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata sharePermit
    ) external override nonReentrant before(deadline) returns (uint256 usdg, uint256 requestId) {
        _pull(SHARES, shares, sharePermit);
        (usdg, requestId) = _sell(shares, minPrice, minUsdg);
        _returnAll(SHARES);
        _returnAll(USDG);
    }

    function sellFix(
        uint256 packs,
        uint256 maxUsdg,
        uint256 minPrice,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata fixPermit,
        Permit calldata usdgPermit
    )
        external
        override
        nonReentrant
        before(deadline)
        returns (uint256 cost, uint256 usdg, uint256 requestId)
    {
        uint256 shares;
        (cost, shares) = _buyBack(packs, maxUsdg, fixPermit, usdgPermit);
        (usdg, requestId) = _sell(shares, minPrice, minUsdg);
        _returnAll(SHARES);
        _returnAll(USDG);
    }

    // ---------------------------------------------------------------- series

    function lockIncome(
        uint256 requestId,
        uint256 packs,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata sharePermit
    ) external override nonReentrant before(deadline) returns (uint256 usdg) {
        if (requestId != 0) {
            EntryRequest memory r = QUEUE.entryRequest(requestId);
            if (r.owner != msg.sender) revert NotRequestOwner(requestId);
            if (r.choice.payout != EntryPayout.Shares) revert ChoiceNotShares(requestId);
            QUEUE.claimEntry(requestId);
        }
        _pull(SHARES, SERIES.previewSplit(packs), sharePermit);
        uint256 seriesId = SERIES.currentSeries();
        Series memory s = SERIES.seriesInfo(seriesId);
        usdg = _split(seriesId, s, packs, 0, minUsdg);
        _returnAll(USDG);
    }

    function buyBackAndExit(
        uint256 packs,
        uint256 maxUsdg,
        uint256 deadline,
        Permit calldata fixPermit,
        Permit calldata usdgPermit
    ) external override nonReentrant before(deadline) returns (uint256 cost, uint256 requestId) {
        uint256 shares;
        (cost, shares) = _buyBack(packs, maxUsdg, fixPermit, usdgPermit);
        SHARES.forceApprove(address(QUEUE), shares);
        requestId = QUEUE.requestExit(shares, msg.sender);
        _returnAll(USDG);
    }

    // ---------------------------------------------------------------- pools

    function createPool(uint256 seriesId) external override nonReentrant returns (address pool) {
        if (_pools[seriesId] != address(0)) revert PoolExists(_pools[seriesId]);
        address yield = SERIES.seriesInfo(seriesId).yield;
        if (yield == address(0)) revert UnknownSeries(seriesId);
        pool = _preparePool(yield, P.YIELD_POOL_FEE, YIELD_START_PRICE, P.SHARE_UNIT);
        _pools[seriesId] = pool;
        emit PoolCreated(seriesId, pool);
    }

    function createSharePool() external override nonReentrant returns (address pool) {
        if (_sharePool != address(0)) revert PoolExists(_sharePool);
        uint256 price = VAULT.sharePrice();
        if (price == 0) revert NoSharePrice();
        pool = _preparePool(address(SHARES), P.SHARE_POOL_FEE, price, P.SHARE_PRICE_SCALE);
        _sharePool = pool;
        emit SharePoolCreated(pool);
    }

    function poolOf(uint256 seriesId) external view override returns (address) {
        return _pools[seriesId];
    }

    function sharePool() external view override returns (address) {
        return _sharePool;
    }

    function vault() external view override returns (address) {
        return address(VAULT);
    }

    /// @dev Pays nothing: a pool moved without liquidity owes and is owed nothing. A pool that would
    /// take tokens has liquidity after all, and is taken as it is.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata)
        external
        view
        override
    {
        if (msg.sender != _moving || amount0Delta > 0 || amount1Delta > 0) revert NotOwed();
    }

    // ---------------------------------------------------------------- steps

    /// @dev Buys FV with `usdg` of the caller up to `maxPrice`, at least `minShares` of it; the rest
    /// asks to enter with `choice`.
    function _buy(uint256 usdg, uint256 maxPrice, uint256 minShares, EntryChoice memory choice)
        private
        returns (uint256 shares, uint256 requestId)
    {
        (uint256 spent, uint256 received) =
            _trade(USDG, SHARES, P.SHARE_POOL_FEE, usdg, _shareLimit(maxPrice), 0);
        if (received < minShares) revert ReceivedTooLittle(received, minShares);
        uint256 rest = usdg - spent;
        if (rest >= MIN_DEPOSIT) {
            USDG.forceApprove(address(QUEUE), rest);
            try QUEUE.requestEntry(rest, 0, msg.sender, choice) returns (uint256 id) {
                requestId = id;
            } catch {
                USDG.forceApprove(address(QUEUE), 0);
            }
        }
        shares = received;
        emit SharesBought(msg.sender, spent, shares, requestId == 0 ? 0 : rest, requestId);
    }

    /// @dev Sells FV down to `minPrice`, for at least `minUsdg`; the rest asks to leave in the name of
    /// the caller.
    function _sell(uint256 shares, uint256 minPrice, uint256 minUsdg)
        private
        returns (uint256 usdg, uint256 requestId)
    {
        uint256 sold;
        (sold, usdg) = _trade(SHARES, USDG, P.SHARE_POOL_FEE, shares, _shareLimit(minPrice), 0);
        if (usdg < minUsdg) revert ReceivedTooLittle(usdg, minUsdg);
        uint256 rest = shares - sold;
        if (rest != 0) {
            SHARES.forceApprove(address(QUEUE), rest);
            try QUEUE.requestExit(rest, msg.sender) returns (uint256 id) {
                requestId = id;
            } catch {
                SHARES.forceApprove(address(QUEUE), 0);
            }
        }
        emit SharesSold(msg.sender, sold, usdg, requestId == 0 ? 0 : rest, requestId);
    }

    /// @dev Buys `packs` Yield of the current series with USDG of the caller and joins them with Fix
    /// of the caller into FV.
    function _buyBack(
        uint256 packs,
        uint256 maxUsdg,
        Permit calldata fixPermit,
        Permit calldata usdgPermit
    ) private returns (uint256 cost, uint256 shares) {
        uint256 seriesId = SERIES.currentSeries();
        Series memory s = SERIES.seriesInfo(seriesId);
        if (POOL_FACTORY.getPool(s.yield, address(USDG), P.YIELD_POOL_FEE) == address(0)) {
            revert NoPool(seriesId);
        }
        _pull(IERC20(s.fix), packs, fixPermit);
        _pull(USDG, maxUsdg, usdgPermit);
        USDG.forceApprove(SWAP_ROUTER, maxUsdg);
        cost = ISwapRouter02(SWAP_ROUTER)
            .exactOutputSingle(
                ISwapRouter02.ExactOutputSingleParams({
                    tokenIn: address(USDG),
                    tokenOut: s.yield,
                    fee: P.YIELD_POOL_FEE,
                    recipient: address(this),
                    amountOut: packs,
                    amountInMaximum: maxUsdg,
                    sqrtPriceLimitX96: 0
                })
            );
        USDG.forceApprove(SWAP_ROUTER, 0);
        shares = SERIES.merge(packs, address(this));
        _returnAll(IERC20(s.fix));
        emit YieldBoughtBack(msg.sender, seriesId, packs, cost);
    }

    /// @dev Splits `packs` from FV in the zap and sells the Yield down to `limit` (none when zero), for
    /// at least `least` USDG in all. Fix goes to the caller, and so does Yield that did not sell.
    function _split(uint256 seriesId, Series memory s, uint256 packs, uint160 limit, uint256 least)
        private
        returns (uint256 usdg)
    {
        SHARES.forceApprove(address(SERIES), PackMath.sharesFor(packs, s.sharesPerPack));
        SERIES.split(packs, address(this));
        (, usdg) = _trade(IERC20(s.yield), USDG, P.YIELD_POOL_FEE, packs, limit, least);
        if (usdg < least) revert ReceivedTooLittle(usdg, least);
        _returnAll(IERC20(s.fix));
        _returnAll(IERC20(s.yield));
        emit IncomeLocked(msg.sender, seriesId, packs, usdg);
    }

    /// @dev Exact input through the router, which stops at `limit` (none when zero) and fails below
    /// `least`. A failed trade moves nothing. Returns what the zap spent and received.
    function _trade(
        IERC20 tokenIn,
        IERC20 tokenOut,
        uint24 fee,
        uint256 amountIn,
        uint160 limit,
        uint256 least
    ) private returns (uint256 spent, uint256 received) {
        uint256 inBefore = tokenIn.balanceOf(address(this));
        uint256 outBefore = tokenOut.balanceOf(address(this));
        tokenIn.forceApprove(SWAP_ROUTER, amountIn);
        // A trade that fails, also for lack of gas, only hurts the caller: nothing moves.
        (bool ok,) = SWAP_ROUTER.call(
            abi.encodeCall(
                ISwapRouter02.exactInputSingle,
                (ISwapRouter02.ExactInputSingleParams({
                        tokenIn: address(tokenIn),
                        tokenOut: address(tokenOut),
                        fee: fee,
                        recipient: address(this),
                        amountIn: amountIn,
                        amountOutMinimum: least,
                        sqrtPriceLimitX96: limit
                    }))
            )
        );
        tokenIn.forceApprove(SWAP_ROUTER, 0);
        if (!ok) return (0, 0);
        spent = inBefore - tokenIn.balanceOf(address(this));
        received = tokenOut.balanceOf(address(this)) - outBefore;
    }

    /// @dev The price limit of FV in its pool.
    function _shareLimit(uint256 price) private view returns (uint160) {
        return SqrtPrice.at(address(SHARES), address(USDG), price, P.SHARE_UNIT);
    }

    /// @dev Creates the pool when it is missing, or moves it to `price` while it has no liquidity.
    function _preparePool(address token, uint24 fee, uint256 price, uint256 units)
        private
        returns (address pool)
    {
        uint160 start = SqrtPrice.at(token, address(USDG), price, units);
        pool = POOL_FACTORY.getPool(token, address(USDG), fee);
        if (pool == address(0)) pool = POOL_FACTORY.createPool(token, address(USDG), fee);
        if (_try(pool, abi.encodeCall(IUniswapV3Pool.initialize, (start)))) return pool;
        if (IUniswapV3Pool(pool).liquidity() != 0) return pool;
        // The pool refuses the direction that moves away from the start price.
        _moving = pool;
        for (uint256 i; i < 2; ++i) {
            _try(
                pool,
                abi.encodeCall(IUniswapV3Pool.swap, (address(this), i == 0, int256(1), start, ""))
            );
        }
        _moving = address(0);
    }

    /// @dev A step of creating a pool that may fail. The zap calls the pool itself, so a step that ran
    /// out of gas leaves at most 1/64 of the gas: then the whole call fails, so that no caller can make a
    /// step fail and record a pool at another price.
    function _try(address target, bytes memory data) private returns (bool ok) {
        uint256 gasBefore = gasleft();
        (ok,) = target.call(data);
        if (!ok && gasleft() <= gasBefore / 63) revert GasTooLow();
    }

    function _pull(IERC20 token, uint256 amount, Permit calldata p) private {
        if (p.deadline != 0) {
            // A permit that someone else already used fails here, and the allowance still counts.
            try IERC20Permit(address(token))
                .permit(msg.sender, address(this), p.value, p.deadline, p.v, p.r, p.s) {}
                catch {}
        }
        token.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @dev T5: what is left of `token` goes to the caller.
    function _returnAll(IERC20 token) private {
        uint256 balance = token.balanceOf(address(this));
        if (balance != 0) token.safeTransfer(msg.sender, balance);
    }
}
