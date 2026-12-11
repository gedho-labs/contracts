// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Script} from "forge-std/Script.sol";

import {IGedhoControl} from "../src/interfaces/IGedhoControl.sol";
import {IGedhoMarkets} from "../src/interfaces/IGedhoMarkets.sol";
import {GedhoMarkets} from "../src/market/GedhoMarkets.sol";
import {MarketTerms} from "../src/types/MarketTerms.sol";
import {ControlDeploy} from "./ControlDeploy.sol";
import {MarketCheck} from "./MarketCheck.sol";
import {MarketDeploy} from "./MarketDeploy.sol";
import {MarketFile} from "./MarketFile.sol";
import {RolesCheck} from "./RolesCheck.sol";

/// @notice Installs one market from its file. Deploys GedhoControl and the list when CONTROL is unset.
/// Registers the market when the signer is Admin. Set MARKET_FILE, SECOND_REPORTER, and when deploying
/// control: ADMIN, GUARDIAN, TREASURY, FEE. Required LIGHTER_MARKET_ID, LIGHTER_SIZE_DECIMALS,
/// LIGHTER_PRICE_DECIMALS, and LIGHTER_MAINTENANCE_MARGIN_BPS must match the file. Forge saves the
/// returned addresses in the broadcast log, from which tools/deployment.mjs writes the deployment file.
contract DeployScript is Script {
    struct Installed {
        IGedhoControl control;
        address markets;
        string label;
        IGedhoMarkets.Set set;
        bool registered;
    }

    function run()
        external
        returns (
            address control,
            address markets,
            address timelock24,
            address timelock72,
            address timelock7d,
            string memory label,
            IGedhoMarkets.Set memory set,
            bool registered
        )
    {
        address deployer = msg.sender;
        vm.startBroadcast(deployer);
        Installed memory i = _install(deployer);
        vm.stopBroadcast();
        IGedhoControl c = i.control;
        (control, markets, label, set, registered) =
        (address(c), i.markets, i.label, i.set, i.registered);
        (timelock24, timelock72, timelock7d) = (c.timelock24(), c.timelock72(), c.timelock7d());
    }

    /// @notice Terms of the market file, checked against the chain and Lighter.
    function _terms(MarketDeploy.Chain memory chain)
        private
        view
        returns (MarketTerms memory terms)
    {
        terms = MarketFile.read(vm.envString("MARKET_FILE"));
        MarketCheck.requireFile(terms, chain);
        uint256 lighterMarket = vm.envUint("LIGHTER_MARKET_ID");
        uint256 lighterSize = vm.envUint("LIGHTER_SIZE_DECIMALS");
        uint256 lighterPrice = vm.envUint("LIGHTER_PRICE_DECIMALS");
        uint256 lighterMargin = vm.envUint("LIGHTER_MAINTENANCE_MARGIN_BPS");
        if (
            lighterMarket > type(uint16).max || lighterSize > type(uint8).max
                || lighterPrice > type(uint8).max || lighterMargin > type(uint16).max
        ) {
            revert MarketCheck.WrongLighter();
        }
        MarketCheck.requireLighter(
            terms,
            MarketCheck.LighterBook({
                marketId: uint16(lighterMarket),
                sizeDecimals: uint8(lighterSize),
                priceDecimals: uint8(lighterPrice),
                maintenanceMarginBps: uint16(lighterMargin)
            })
        );
    }

    function _install(address deployer) private returns (Installed memory) {
        MarketDeploy.Chain memory chain = MarketCheck.requireChain();
        MarketTerms memory terms = _terms(chain);
        (IGedhoControl control, GedhoMarkets markets) = _control(terms.label, deployer);
        IGedhoMarkets.Set memory set = _market(control, terms, chain, deployer);
        bool registered = deployer == control.admin();
        if (registered) markets.add(set);
        return Installed(control, address(markets), terms.label, set, registered);
    }

    /// @notice GedhoControl and the list given by CONTROL and MARKETS, or new ones.
    function _control(string memory label, address deployer)
        private
        returns (IGedhoControl control, GedhoMarkets markets)
    {
        address existing = vm.envOr("CONTROL", address(0));
        if (existing != address(0)) {
            control = IGedhoControl(existing);
            markets = GedhoMarkets(vm.envAddress("MARKETS"));
            RolesCheck.requireSeparate(control.guardian(), control.admin());
            if (markets.idOf(label) != 0) revert IGedhoMarkets.LabelTaken(label);
        } else {
            ControlDeploy.Deployment memory proto = ControlDeploy.deploy(
                vm.envAddress("ADMIN"),
                vm.envAddress("GUARDIAN"),
                vm.envAddress("TREASURY"),
                vm.envUint("FEE"),
                deployer
            );
            control = proto.control;
            markets = proto.markets;
        }
    }

    function _market(
        IGedhoControl control,
        MarketTerms memory terms,
        MarketDeploy.Chain memory chain,
        address deployer
    ) private returns (IGedhoMarkets.Set memory) {
        return MarketDeploy.deploy(
            control, terms, chain, vm.envAddress("SECOND_REPORTER"), deployer
        )
        .set;
    }
}
