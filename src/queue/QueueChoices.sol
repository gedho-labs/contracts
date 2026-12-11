// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ISwapRouter02, IUniswapV3Factory} from "../interfaces/IUniswapV3.sol";
import {PackMath} from "../libraries/PackMath.sol";
import {SqrtPrice} from "../libraries/SqrtPrice.sol";
import {EntryPayout, EntryRequest, Round, Series, Status} from "../types/GedhoTypes.sol";
import {QueueEntries} from "./QueueEntries.sol";

/// @notice What the owner of an entry chose to receive instead of FV, carried out by anyone.
abstract contract QueueChoices is QueueEntries {
    using SafeERC20 for IERC20;

    function fulfillEntry(uint256 requestId)
        external
        override
        whenNotPaused
        nonReentrant
        returns (EntryPayout payout, uint256 shares, uint256 packs, uint256 usdg)
    {
        EntryRequest storage r = _q().entries[requestId];
        if (r.owner == address(0) || r.cancelled) revert RequestClosed(requestId);
        payout = r.choice.payout;
        if (payout == EntryPayout.Shares) revert NoChoice(requestId);
        Round storage rd = _finalRound(r.batch);
        if (!_ended(rd)) revert NothingToClaim(requestId);
        if (r.sharesPaid) revert RequestClosed(requestId);
        (shares,,,) = _parts(r, rd);
        if (shares == 0) revert NothingToClaim(requestId);
        r.sharesPaid = true;

        address owner = r.owner;
        Series memory s = SERIES.seriesInfo(r.choice.seriesId);
        packs = _packsOf(r.choice.seriesId, s, shares);
        if (packs == 0) {
            payout = EntryPayout.Shares;
        } else {
            uint256 locked = PackMath.sharesFor(packs, s.sharesPerPack);
            shares -= locked;
            IERC20(address(VAULT)).forceApprove(address(SERIES), locked);
            bool sells = payout == EntryPayout.FixAndUsdg;
            SERIES.split(packs, sells ? address(this) : owner);
            if (sells) {
                IERC20(s.fix).safeTransfer(owner, packs);
                usdg = _sellYield(s.yield, packs, r.choice.minYieldPrice, owner);
                if (usdg == 0) payout = EntryPayout.FixAndYield;
            }
        }
        emit EntryFulfilled(requestId, owner, payout, shares, packs, usdg);
        if (shares != 0) IERC20(address(VAULT)).safeTransfer(owner, shares);
    }

    /// @dev Whole packs of `shares` in the chosen series, zero when it no longer splits.
    function _packsOf(uint256 seriesId, Series memory s, uint256 shares)
        private
        view
        returns (uint256 packs)
    {
        if (seriesId != SERIES.currentSeries() || block.timestamp >= s.maturity) return 0;
        if (VAULT.baseStatus() == Status.WindDown) return 0;
        packs = PackMath.packsIn(shares, s.sharesPerPack);
    }

    /// @dev Sells the Yield in its pool down to the price where one Yield, after the fee of the pool,
    /// pays the least price of the owner. What does not sell goes to the owner as Yield, so nobody can
    /// take it below that price. The sale always gets TRY_GAS, so that no caller can turn the choice into
    /// Fix and Yield by sending too little gas.
    function _sellYield(address yield, uint256 packs, uint256 minPrice, address owner)
        private
        returns (uint256 usdg)
    {
        uint160 limit = SqrtPrice.forSale(yield, address(USDG), minPrice, P.YIELD_POOL_FEE);
        address pool =
            IUniswapV3Factory(POOL_FACTORY).getPool(yield, address(USDG), P.YIELD_POOL_FEE);
        uint256 sold;
        if (pool != address(0)) {
            uint256 usdgBefore = USDG.balanceOf(address(this));
            uint256 yieldBefore = IERC20(yield).balanceOf(address(this));
            IERC20(yield).forceApprove(SWAP_ROUTER, packs);
            // With less, the call would get less than TRY_GAS.
            if (gasleft() < P.TRY_GAS + P.TRY_GAS / 63 + 10_000) revert GasTooLow();
            (bool ok,) = SWAP_ROUTER.call{gas: P.TRY_GAS}(
                abi.encodeCall(
                    ISwapRouter02.exactInputSingle,
                    (ISwapRouter02.ExactInputSingleParams({
                            tokenIn: yield,
                            tokenOut: address(USDG),
                            fee: P.YIELD_POOL_FEE,
                            recipient: address(this),
                            amountIn: packs,
                            amountOutMinimum: 0,
                            sqrtPriceLimitX96: limit
                        }))
                )
            );
            IERC20(yield).forceApprove(SWAP_ROUTER, 0);
            if (ok) {
                usdg = USDG.balanceOf(address(this)) - usdgBefore;
                sold = yieldBefore - IERC20(yield).balanceOf(address(this));
            }
        }
        if (usdg != 0) USDG.safeTransfer(owner, usdg);
        if (sold < packs) IERC20(yield).safeTransfer(owner, packs - sold);
    }
}
