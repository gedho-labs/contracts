// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";

/// @notice The proxy of the Lighter contract.
interface ILighterProxy {
    function getTarget() external view returns (address);
    function getMaster() external view returns (address);
}

/// @notice The contract that upgrades Lighter.
interface ILighterGatekeeper {
    function getMaster() external view returns (address);
    function securityCouncilAddress() external view returns (address);
    function managedContracts(uint256 index) external view returns (address);
    function versionId() external view returns (uint256);
    function upgradeStartTimestamp() external view returns (uint256);
    function startUpgrade(address[] calldata newTargets) external;
    function cutUpgradeNoticePeriod(uint256 upgradeStartTimestamp) external;
    function startPreparation() external returns (bool);
    function finishUpgrade(bytes[] calldata targetsUpgradeParameters) external;
}

/// @notice The Lighter that the way out of the vault was checked against. When Lighter changes, these
/// tests fail, and the way out is checked again on the new code.
contract LighterUpgradeForkTest is Test {
    ILighterProxy internal constant LIGHTER = ILighterProxy(RobinhoodChain.ZK_LIGHTER);
    address internal constant IMPLEMENTATION = 0xABC46EA5F2F8528aB48785f445FF06d4EEd6ce70;
    bytes32 internal constant IMPLEMENTATION_CODE =
        0x22b382670c7326ed527ae40fa6e650928885c3ab9ea2336d3fbec1f4ba1174cd;
    address internal constant DESERT_VERIFIER = 0x93c83bdA3A45241729Ce150C1e3677bA7389c0D0;
    bytes32 internal constant DESERT_VERIFIER_CODE =
        0xd7724b78aee798c98d40ed1c7001d5eb69139aeada5d1ed1cde1366f37cba69b;
    /// @dev Storage slot of the desert verifier in the Lighter contract.
    uint256 internal constant DESERT_VERIFIER_SLOT = 5;
    ILighterGatekeeper internal constant GATEKEEPER =
        ILighterGatekeeper(0x43CfF77CD060A155dCe5deb12B93b875f69F2716);
    /// @dev Governance, the verifier of batches, and Lighter.
    uint256 internal constant MANAGED = 3;
    /// @dev Neither can change: the proxy only takes new code from its master, the gatekeeper.
    bytes32 internal constant PROXY_CODE =
        0x19dbf90d4b88806f0ae0be5977d55062fcdf65210889d88ccd80ed25aae5aa5e;
    bytes32 internal constant GATEKEEPER_CODE =
        0x0f3a496d85f246bb8ec1e6c1b21010243dc0efdf3f87c00f6e62f7c1a9b1648a;

    function setUp() public view {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
    }

    function test_lighterIsTheOneChecked() public view {
        assertEq(LIGHTER.getTarget(), IMPLEMENTATION, "Lighter changed its code");
        assertEq(IMPLEMENTATION.codehash, IMPLEMENTATION_CODE);
        address verifier =
            address(uint160(uint256(vm.load(address(LIGHTER), bytes32(DESERT_VERIFIER_SLOT)))));
        assertEq(verifier, DESERT_VERIFIER, "Lighter changed the check of exit proofs");
        assertEq(DESERT_VERIFIER.codehash, DESERT_VERIFIER_CODE);
    }

    // ---------------------------------------------------------------- upgrades

    /// @dev Nobody but the gatekeeper can replace the code of Lighter.
    function test_onlyTheGatekeeperUpgradesLighter() public view {
        assertEq(address(LIGHTER).codehash, PROXY_CODE);
        assertEq(address(GATEKEEPER).codehash, GATEKEEPER_CODE);
        assertEq(LIGHTER.getMaster(), address(GATEKEEPER));
        assertEq(GATEKEEPER.managedContracts(MANAGED - 1), address(LIGHTER));
    }

    /// @dev The same upgrade, with nothing in it, passes while Lighter runs.
    function test_upgradeWhileLighterRuns() public {
        uint256 version = GATEKEEPER.versionId();
        _prepareUpgrade();
        address master = GATEKEEPER.getMaster();
        vm.prank(master);
        GATEKEEPER.finishUpgrade(new bytes[](MANAGED));
        assertEq(GATEKEEPER.versionId(), version + 1);
    }

    /// @dev Once Lighter stopped, its code and its last state stay as they are, even with the wait cut.
    function test_noUpgradeAfterLighterStopped() public {
        _prepareUpgrade();
        _stop();
        address master = GATEKEEPER.getMaster();
        vm.prank(master);
        vm.expectRevert(bytes("fpu13"));
        GATEKEEPER.finishUpgrade(new bytes[](MANAGED));
    }

    /// @dev An upgrade that replaces nothing, with the wait cut to zero as on 3 December 2026.
    function _prepareUpgrade() private {
        address master = GATEKEEPER.getMaster();
        vm.prank(master);
        GATEKEEPER.startUpgrade(new address[](MANAGED));
        address council = GATEKEEPER.securityCouncilAddress();
        uint256 started = GATEKEEPER.upgradeStartTimestamp();
        vm.prank(council);
        GATEKEEPER.cutUpgradeNoticePeriod(started);
        vm.prank(master);
        assertTrue(GATEKEEPER.startPreparation());
    }

    /// @dev A command of this contract waits past its deadline, then anyone stops Lighter.
    function _stop() private {
        IZkLighter lighter = IZkLighter(address(LIGHTER));
        IERC20 usdg = IERC20(RobinhoodChain.USDG);
        vm.prank(address(LIGHTER));
        usdg.transfer(address(this), 10e6);
        usdg.approve(address(LIGHTER), 10e6);
        lighter.deposit(address(this), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, 10e6);
        vm.warp(vm.getBlockTimestamp() + lighter.PRIORITY_EXPIRATION());
        assertTrue(lighter.activateDesertMode());
    }
}
