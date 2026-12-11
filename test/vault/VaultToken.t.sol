// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {
    ERC20PermitUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";

import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {IVaultHarness, VaultHarness} from "./VaultHarness.sol";
import {VaultSetup} from "./VaultSetup.sol";

contract VaultTokenTest is VaultSetup {
    function test_token() public view {
        assertEq(vault.name(), "ETH Gedho Vault");
        assertEq(vault.symbol(), "gFV-ETH");
        assertEq(vault.decimals(), 18);
        assertEq(vault.totalSupply(), 0);
    }

    function test_start() public view {
        assertEq(address(vault.market()), address(market));
        assertEq(market.usdg(), address(usdg));
        assertEq(vault.codec(), address(codec));
        assertEq(uint8(vault.baseStatus()), uint8(Status.NoShort));
    }

    /// @dev A second vault, of a market that differs only in its label.
    function _otherVault() private returns (IVaultHarness other) {
        terms.label = "BTC";
        market = _newMarket();
        codec = new MockCodec(market, address(lighter));
        other = _newVault(_addresses());
    }

    function test_tokenOfAnotherMarket() public {
        IVaultHarness other = _otherVault();
        assertEq(other.name(), "BTC Gedho Vault");
        assertEq(other.symbol(), "gFV-BTC");
        assertEq(address(other.market()), address(market));
    }

    /// @dev The vault refuses it when it starts.
    function test_codecOfAnotherMarket() public {
        GedhoMarket first = market;
        market = _newMarket();
        VaultAddresses memory a = _addresses();
        (address extension, address windDown) = _newCode(a);
        address implementation = address(new VaultHarness(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongMarket.selector, first));
        _proxy(implementation);
    }

    function _permit(IVaultHarness signed, address owner, uint256 key)
        private
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 permit = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                owner,
                stranger,
                5e18,
                0,
                vm.getBlockTimestamp()
            )
        );
        return
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", signed.DOMAIN_SEPARATOR(), permit)));
    }

    function test_permit() public {
        (address owner, uint256 key) = makeAddrAndKey("gedho.owner");
        (uint8 v, bytes32 r, bytes32 s) = _permit(vault, owner, key);
        vault.permit(owner, stranger, 5e18, vm.getBlockTimestamp(), v, r, s);
        assertEq(vault.allowance(owner, stranger), 5e18);
        assertEq(vault.nonces(owner), 1);
    }

    function test_domainOfThePermit() public {
        IVaultHarness other = _otherVault();
        (, string memory name,,,,,) = vault.eip712Domain();
        assertEq(name, "ETH Gedho Vault");
        (, name,,,,,) = other.eip712Domain();
        assertEq(name, "BTC Gedho Vault");
    }

    function test_permitOfAnotherMarket() public {
        (address owner, uint256 key) = makeAddrAndKey("gedho.owner");
        (uint8 v, bytes32 r, bytes32 s) = _permit(vault, owner, key);
        IVaultHarness other = _otherVault();
        vm.expectPartialRevert(ERC20PermitUpgradeable.ERC2612InvalidSigner.selector);
        other.permit(owner, stranger, 5e18, vm.getBlockTimestamp(), v, r, s);
    }
}
