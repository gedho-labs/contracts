// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MarketCheck} from "../../script/MarketCheck.sol";
import {MarketDeploy} from "../../script/MarketDeploy.sol";
import {MarketFile} from "../../script/MarketFile.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {RobinhoodTestnet} from "../../src/config/RobinhoodTestnet.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";

contract MarketCheckChainTest is Test {
    function chain() external view returns (MarketDeploy.Chain memory) {
        return MarketCheck.chain();
    }

    function test_mainnetAddresses() public {
        vm.chainId(RobinhoodChain.CHAIN_ID);
        MarketDeploy.Chain memory c = this.chain();
        assertEq(c.usdg, RobinhoodChain.USDG);
        assertEq(c.lighter, RobinhoodChain.ZK_LIGHTER);
        assertEq(c.poolFactory, RobinhoodChain.UNISWAP_V3_FACTORY);
    }

    function test_testnetStopsUntilItsAddressesAreFilled() public {
        vm.chainId(RobinhoodTestnet.CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSelector(
                MarketCheck.ChainNotConfigured.selector, RobinhoodTestnet.CHAIN_ID
            )
        );
        this.chain();
    }

    function test_anotherChainIsRefused() public {
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(MarketCheck.WrongChain.selector, 1));
        this.chain();
    }

    function requireFile(MarketTerms memory t) external view {
        MarketCheck.requireFile(
            t, MarketDeploy.Chain(address(1), address(1), address(1), address(1), address(1))
        );
    }

    function test_testnetFileReadsAndStopsWithoutFeedAndPool() public {
        MarketTerms memory t = MarketFile.read("markets/testnet/ETH.json");
        assertEq(t.lighterMarket, 4095);
        assertEq(uint256(t.lighterSizeDecimals) + t.lighterPriceDecimals, 6);
        vm.expectRevert(MarketCheck.MarketNotConfigured.selector);
        this.requireFile(t);
    }

    /// @dev The testnet has no BTC token yet, so the asset waits with the feed and the pool.
    function test_testnetBtcFileReadsAndStopsWithoutAssetFeedAndPool() public {
        MarketTerms memory t = MarketFile.read("markets/testnet/BTC.json");
        assertEq(t.lighterMarket, 4096);
        assertEq(t.lighterSizeDecimals, 5);
        assertEq(t.lighterPriceDecimals, 1);
        assertEq(t.asset, address(0));
        vm.expectRevert(MarketCheck.MarketNotConfigured.selector);
        this.requireFile(t);
    }
}
