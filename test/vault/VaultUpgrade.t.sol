// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {IGedhoAccess, IGedhoUpgradeable} from "../../src/interfaces/IGedhoControl.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ExtensionHarness} from "./ExtensionHarness.sol";
import {VaultHarness} from "./VaultHarness.sol";
import {VaultSetup} from "./VaultSetup.sol";
import {WindDownHarness} from "./WindDownHarness.sol";

/// @notice The next version of the vault, with nothing else changed.
contract VaultHarnessV2 is VaultHarness {
    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultHarness(a, extension, windDown)
    {}

    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice The vault behind its proxy: who upgrades it, and what an upgrade keeps.
contract VaultUpgradeTest is VaultSetup {
    address internal holder = makeAddr("gedho.holder");

    function setUp() public override {
        super.setUp();
        _seed();
        vault.mint(holder, 7e18);
        vault.setBaseStatus(Status.Normal);
    }

    /// @dev New code for this vault: its other code is built for the address of the proxy.
    function _nextVersion(VaultAddresses memory a) internal returns (address) {
        (address extension, address windDown) = _codeFor(a, address(vault));
        return address(new VaultHarnessV2(a, extension, windDown));
    }

    function _upgrade(address implementation) internal {
        vm.prank(address(timelock72));
        UUPSUpgradeable(address(vault)).upgradeToAndCall(implementation, "");
    }

    function test_upgradeThrough72HoursKeepsEverything() public {
        Book memory b = vault.book();
        uint256 supply = vault.totalSupply();
        uint48 account = vault.lighterAccount();
        address next = _nextVersion(_addresses());
        bytes memory data = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (next, ""));
        _throughTimelock(timelock72, address(vault), data);

        assertEq(vault.version(), 2);
        assertEq(vault.balanceOf(holder), 7e18);
        assertEq(vault.totalSupply(), supply);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(uint8(vault.baseStatus()), uint8(Status.Normal));
        assertEq(vault.lighterAccount(), account);
        assertEq(vault.codec(), address(codec));
        assertEq(vault.name(), "ETH Gedho Vault");
    }

    function test_onlyThe72HourTimelockUpgrades() public {
        address next = _nextVersion(_addresses());
        address[3] memory callers = [admin, guardian, address(timelock24)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IGedhoAccess.NotTimelock.selector);
            UUPSUpgradeable(address(vault)).upgradeToAndCall(next, "");
        }
    }

    function test_versionMustRise() public {
        VaultAddresses memory a = _addresses();
        (address extension, address windDown) = _codeFor(a, address(vault));
        address same = address(new VaultHarness(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.VersionNotHigher.selector, 1, 1));
        _upgrade(same);
    }

    /// @dev Code built with other values, here another position manager, is refused.
    function test_otherValuesAreRefused() public {
        VaultAddresses memory a = _addresses();
        a.positionManager = stranger;
        address other = _nextVersion(a);
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        _upgrade(other);
    }

    function test_extensionOfAnotherAddressIsRefused() public {
        VaultAddresses memory a = _addresses();
        address extension = address(new ExtensionHarness(a, stranger));
        (, address windDown) = _codeFor(a, address(vault));
        address next = address(new VaultHarnessV2(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongExtension.selector, extension));
        _upgrade(next);
    }

    function test_windDownOfAnotherAddressIsRefused() public {
        VaultAddresses memory a = _addresses();
        (address extension,) = _codeFor(a, address(vault));
        address windDown = address(new WindDownHarness(a, stranger));
        address next = address(new VaultHarnessV2(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongExtension.selector, windDown));
        _upgrade(next);
    }

    function test_initializeOnlyOnceAndNeverOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vault.initialize(address(codec));
        VaultAddresses memory a = _addresses();
        VaultHarness implementation = new VaultHarness(a, vaultExtension, vaultWindDown);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(address(codec));
    }

    /// @dev The other code has no upgrade of its own: the vault answers it with its own code.
    function test_onlyTheVaultUpgrades() public view {
        string memory json = vm.readFile("out/ExtensionSize.sol/ExtensionSize.json");
        assertFalse(vm.keyExistsJson(json, ".methodIdentifiers['upgradeToAndCall(address,bytes)']"));
        json = vm.readFile("out/WindDownSize.sol/WindDownSize.json");
        assertFalse(vm.keyExistsJson(json, ".methodIdentifiers['upgradeToAndCall(address,bytes)']"));
        json = vm.readFile("out/VaultSize.sol/VaultSize.json");
        assertTrue(vm.keyExistsJson(json, ".methodIdentifiers['upgradeToAndCall(address,bytes)']"));
    }

    function test_setOperatorOnlyThrough24Hours() public {
        vm.prank(address(timelock72));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        vault.setOperator(stranger, 4, "");
    }

    function test_setCodecOnlyThrough72Hours() public {
        vm.prank(address(timelock24));
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        vault.setCodec(stranger);
    }

    /// @dev The data of the vault is in the slot of ERC-7201 for "gedho.storage.Vault". The book comes first.
    function test_storageIsInItsNamespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("gedho.storage.Vault")) - 1))
            & ~bytes32(uint256(0xff));
        bytes32 collateral = vm.load(address(vault), bytes32(uint256(slot) + 1));
        assertEq(int256(uint256(collateral)), vault.book().collateral);
        assertGt(vault.book().collateral, 0);
    }
}
