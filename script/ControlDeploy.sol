// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {GedhoControl} from "../src/control/GedhoControl.sol";
import {IGedhoControl} from "../src/interfaces/IGedhoControl.sol";
import {GedhoMarkets} from "../src/market/GedhoMarkets.sol";
import {RolesCheck} from "./RolesCheck.sol";

/// @notice Deploys GedhoControl behind its proxy, the three timelocks, and the list of markets.
library ControlDeploy {
    struct Deployment {
        IGedhoControl control;
        GedhoMarkets markets;
        TimelockController timelock24;
        TimelockController timelock72;
        TimelockController timelock7d;
    }

    /// @param deployer Signs `grantRole` on TL24 and TL72, then renounces. In `forge script` this is
    /// the signer, not the ephemeral script contract.
    function deploy(
        address admin,
        address guardian,
        address treasury,
        uint256 fee,
        address deployer
    ) internal returns (Deployment memory d) {
        RolesCheck.requireSeparate(guardian, admin);
        address[] memory team = new address[](1);
        team[0] = admin;
        d.timelock7d = new TimelockController(7 days, team, team, address(0));
        d.timelock24 = _shorter(24 hours, team, guardian, d.timelock7d, deployer);
        d.timelock72 = _shorter(72 hours, team, guardian, d.timelock7d, deployer);
        IGedhoControl.Roles memory roles = IGedhoControl.Roles({
            admin: admin,
            guardian: guardian,
            timelock24: address(d.timelock24),
            timelock72: address(d.timelock72),
            timelock7d: address(d.timelock7d),
            treasury: treasury
        });
        d.control = IGedhoControl(
            address(
                new ERC1967Proxy(
                    address(new GedhoControl()),
                    abi.encodeCall(IGedhoControl.initialize, (roles, fee))
                )
            )
        );
        d.markets = new GedhoMarkets(d.control);
    }

    function _shorter(
        uint256 delay,
        address[] memory team,
        address guardian,
        TimelockController timelock7d,
        address deployer
    ) private returns (TimelockController timelock) {
        timelock = new TimelockController(delay, team, team, deployer);
        bytes32 adminRole = timelock.DEFAULT_ADMIN_ROLE();
        timelock.grantRole(timelock.CANCELLER_ROLE(), guardian);
        timelock.grantRole(adminRole, address(timelock7d));
        timelock.revokeRole(adminRole, address(timelock));
        timelock.renounceRole(adminRole, deployer);
    }
}
