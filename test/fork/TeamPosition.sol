// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";
import {TickPrice} from "../mocks/TickPrice.sol";

/// @notice The part of the position manager of Uniswap v3 that the team uses to add liquidity.
interface IPositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
}

/// @notice Liquidity of the team through the live position manager, between two prices in USDG for
/// 1e18 of `token`, rounded inwards to the ticks of the pool. With both prices below the price now it
/// takes only USDG. The caller approved the position manager.
library TeamPosition {
    IPositionManager internal constant POSITIONS =
        IPositionManager(RobinhoodChain.UNISWAP_V3_POSITION_MANAGER);

    function add(
        address token,
        address usdg,
        uint24 fee,
        uint256 low,
        uint256 high,
        uint256 tokenAmount,
        uint256 usdgAmount
    ) internal {
        int24 spacing = fee == 500 ? int24(10) : int24(200);
        int24 a = TickPrice.tickAt(SqrtPrice.at(token, usdg, low, 1e18));
        int24 b = TickPrice.tickAt(SqrtPrice.at(token, usdg, high, 1e18));
        (int24 lower, int24 upper) = a < b ? (a, b) : (b, a);
        lower = (lower / spacing + 1) * spacing;
        upper = (upper / spacing - 1) * spacing;
        bool tokenFirst = token < usdg;
        POSITIONS.mint(
            IPositionManager.MintParams({
                token0: tokenFirst ? token : usdg,
                token1: tokenFirst ? usdg : token,
                fee: fee,
                tickLower: lower,
                tickUpper: upper,
                amount0Desired: tokenFirst ? tokenAmount : usdgAmount,
                amount1Desired: tokenFirst ? usdgAmount : tokenAmount,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp
            })
        );
    }
}
