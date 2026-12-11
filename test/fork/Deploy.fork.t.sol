// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {ControlDeploy} from "../../script/ControlDeploy.sol";
import {MarketCheck} from "../../script/MarketCheck.sol";
import {MarketDeploy} from "../../script/MarketDeploy.sol";
import {MarketFile} from "../../script/MarketFile.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";

/// @notice Two market files install on a Robinhood Chain fork without changing contract code.
contract DeployForkTest is Test {
    address internal admin = makeAddr("gedho.admin");
    address internal guardian = makeAddr("gedho.guardian");
    address internal treasury = makeAddr("gedho.treasury");
    address internal reporter = makeAddr("gedho.secondReporter");

    function setUp() public view {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
    }

    function test_secondFileInstallsOnTheFork() public {
        MarketCheck.requireChain();
        ControlDeploy.Deployment memory proto =
            ControlDeploy.deploy(admin, guardian, treasury, 0.1e18, address(this));

        MarketDeploy.Deployment memory eth = _install(proto, "markets/ETH.json", address(this));
        vm.prank(admin);
        proto.markets.add(eth.set);
        MarketDeploy.Deployment memory eth2 =
            _install(proto, "test/fixtures/ETH2.json", address(this));
        vm.prank(admin);
        proto.markets.add(eth2.set);

        assertEq(proto.markets.count(), 2);
        assertEq(proto.markets.idOf("ETH"), 1);
        assertEq(proto.markets.idOf("ETH2"), 2);
        assertEq(IGedhoVault(eth.set.vault).market().label(), "ETH");
        assertEq(IGedhoVault(eth2.set.vault).market().label(), "ETH2");
        assertTrue(eth.set.vault != eth2.set.vault);
    }

    function test_btcFileInstallsOnTheFork() public {
        MarketCheck.requireChain();
        ControlDeploy.Deployment memory proto =
            ControlDeploy.deploy(admin, guardian, treasury, 0.1e18, address(this));
        MarketDeploy.Deployment memory btc = _install(proto, "markets/BTC.json", address(this));
        vm.prank(admin);
        proto.markets.add(btc.set);
        MarketDeploy.Deployment memory eth = _install(proto, "markets/ETH.json", address(this));
        vm.prank(admin);
        proto.markets.add(eth.set);

        assertEq(proto.markets.count(), 2);
        assertEq(proto.markets.idOf("BTC"), 1);
        assertEq(proto.markets.idOf("ETH"), 2);
        assertEq(IGedhoVault(btc.set.vault).market().label(), "BTC");
        assertTrue(btc.set.vault != eth.set.vault);
    }

    function test_installFromAWalletOnTheFork() public {
        uint256 pk = uint256(keccak256("gedho.deployer"));
        address wallet = vm.addr(pk);
        vm.deal(wallet, 1000 ether);
        vm.startBroadcast(pk);
        ControlDeploy.Deployment memory proto =
            ControlDeploy.deploy(admin, guardian, treasury, 0.1e18, wallet);
        MarketDeploy.Deployment memory eth = _install(proto, "markets/ETH.json", wallet);
        vm.stopBroadcast();
        vm.prank(admin);
        proto.markets.add(eth.set);
        assertEq(proto.markets.idOf("ETH"), 1);
        assertEq(IGedhoVault(eth.set.vault).market().label(), "ETH");
    }

    function test_ethFileMatchesLighter() public view {
        MarketCheck.requireLighter(
            MarketFile.read("markets/ETH.json"),
            MarketCheck.LighterBook({
                marketId: 0, sizeDecimals: 4, priceDecimals: 2, maintenanceMarginBps: 120
            })
        );
    }

    function test_btcFileMatchesLighter() public view {
        MarketCheck.requireLighter(
            MarketFile.read("markets/BTC.json"),
            MarketCheck.LighterBook({
                marketId: 1, sizeDecimals: 5, priceDecimals: 1, maintenanceMarginBps: 120
            })
        );
    }

    function _install(ControlDeploy.Deployment memory proto, string memory path, address deployer)
        private
        returns (MarketDeploy.Deployment memory)
    {
        MarketTerms memory terms = MarketFile.read(path);
        MarketDeploy.Chain memory chain = MarketCheck.chain();
        MarketCheck.requireFile(terms, chain);
        return MarketDeploy.deploy(proto.control, terms, chain, reporter, deployer);
    }
}
