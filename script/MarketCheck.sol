// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {RobinhoodChain} from "../src/config/RobinhoodChain.sol";
import {RobinhoodTestnet} from "../src/config/RobinhoodTestnet.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";
import {
    IUniswapV3Factory,
    IUniswapV3Periphery,
    IUniswapV3Pool
} from "../src/interfaces/IUniswapV3.sol";
import {MarketTerms} from "../src/types/MarketTerms.sol";
import {MarketDeploy} from "./MarketDeploy.sol";

/// @notice Checks that a market file matches the chain and Lighter before anything is deployed.
library MarketCheck {
    /// @notice This is neither Robinhood Chain nor its testnet.
    error WrongChain(uint256 id);
    /// @notice The addresses of this chain are not filled in yet.
    error ChainNotConfigured(uint256 id);
    /// @notice An address of the chain is not the one this code is built for.
    error WrongChainAddress();
    /// @notice The file does not match Lighter, or size and price decimals do not add to 6.
    error WrongLighter();
    /// @notice The asset, the feed or the pool is not what the file says.
    error WrongMarket();
    /// @notice The file has no feed or no pool yet.
    error MarketNotConfigured();

    /// @notice Size and price decimals of one Lighter market, and its maintenance margin
    /// (`maintenance_margin_fraction`, in basis points). The decimals add to 6 on every market.
    struct LighterBook {
        uint16 marketId;
        uint8 sizeDecimals;
        uint8 priceDecimals;
        uint16 maintenanceMarginBps;
    }

    /// @notice The addresses of the chain the script runs on. Stops on any other chain, and on a
    /// chain whose addresses are not filled in.
    function chain() internal view returns (MarketDeploy.Chain memory c) {
        if (block.chainid == RobinhoodChain.CHAIN_ID) {
            c = MarketDeploy.Chain({
                usdg: RobinhoodChain.USDG,
                lighter: RobinhoodChain.ZK_LIGHTER,
                swapRouter: RobinhoodChain.UNISWAP_V3_SWAP_ROUTER,
                poolFactory: RobinhoodChain.UNISWAP_V3_FACTORY,
                positionManager: RobinhoodChain.UNISWAP_V3_POSITION_MANAGER
            });
        } else if (block.chainid == RobinhoodTestnet.CHAIN_ID) {
            c = MarketDeploy.Chain({
                usdg: RobinhoodTestnet.USDG,
                lighter: RobinhoodTestnet.ZK_LIGHTER,
                swapRouter: RobinhoodTestnet.UNISWAP_V3_SWAP_ROUTER,
                poolFactory: RobinhoodTestnet.UNISWAP_V3_FACTORY,
                positionManager: RobinhoodTestnet.UNISWAP_V3_POSITION_MANAGER
            });
        } else {
            revert WrongChain(block.chainid);
        }
        if (
            c.usdg == address(0) || c.lighter == address(0) || c.swapRouter == address(0)
                || c.poolFactory == address(0) || c.positionManager == address(0)
        ) revert ChainNotConfigured(block.chainid);
    }

    function requireChain() internal view returns (MarketDeploy.Chain memory c) {
        c = chain();
        if (IUniswapV3Periphery(c.swapRouter).factory() != c.poolFactory) {
            revert WrongChainAddress();
        }
        if (IUniswapV3Periphery(c.positionManager).factory() != c.poolFactory) {
            revert WrongChainAddress();
        }
        if (IERC20Metadata(c.usdg).decimals() != RobinhoodChain.USDG_DECIMALS) {
            revert WrongChainAddress();
        }
    }

    function requireFile(MarketTerms memory t, MarketDeploy.Chain memory c) internal view {
        if (t.asset == address(0) || t.priceFeed == address(0) || t.pool == address(0)) {
            revert MarketNotConfigured();
        }
        if (IERC20Metadata(t.asset).decimals() < 8) revert WrongMarket();
        if (IAggregatorV3(t.priceFeed).decimals() != RobinhoodChain.CHAINLINK_DECIMALS) {
            revert WrongMarket();
        }
        uint24 fee = IUniswapV3Pool(t.pool).fee();
        if (IUniswapV3Factory(c.poolFactory).getPool(t.asset, c.usdg, fee) != t.pool) {
            revert WrongMarket();
        }
        _requireLighterDecimals(t);
    }

    function requireLighter(MarketTerms memory t, LighterBook memory book) internal pure {
        _requireLighterDecimals(t);
        if (
            t.lighterMarket != book.marketId || t.lighterSizeDecimals != book.sizeDecimals
                || t.lighterPriceDecimals != book.priceDecimals
                || t.maintenanceMarginBps != book.maintenanceMarginBps
        ) revert WrongLighter();
    }

    function _requireLighterDecimals(MarketTerms memory t) private pure {
        if (uint256(t.lighterSizeDecimals) + t.lighterPriceDecimals != 6) revert WrongLighter();
    }
}
