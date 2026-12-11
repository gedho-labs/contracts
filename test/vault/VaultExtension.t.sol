// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ExtensionSize} from "./ExtensionSize.sol";
import {VaultSetup} from "./VaultSetup.sol";
import {VaultSize} from "./VaultSize.sol";
import {WindDownSize} from "./WindDownSize.sol";

/// @notice Runs the code of another contract for itself.
contract Borrower {
    function borrow(address extension, bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory result) = extension.delegatecall(data);
        if (!ok) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        return result;
    }
}

/// @notice The three contracts of the code of the vault, as they are deployed.
contract VaultExtensionTest is VaultSetup {
    /// @dev The ERC-20 functions of OpenZeppelin that cannot be overridden. It only names the extension.
    string internal constant NOT_GUARDED = "DOMAIN_SEPARATOR()";

    /// @dev The proxy of VaultSize.
    address internal sizeVault;
    ExtensionSize internal sizeExtension;
    WindDownSize internal sizeWindDown;

    function setUp() public override {
        super.setUp();
        VaultAddresses memory a = _addresses();
        address proxy = _proxyAfterNext();
        sizeExtension = ExtensionSize(_deployExtension(a, proxy));
        sizeWindDown = WindDownSize(_deployWindDown(a, proxy));
        sizeVault = address(
            _proxy(address(new VaultSize(a, address(sizeExtension), address(sizeWindDown))))
        );
    }

    /// @dev The contracts that the vault runs with delegatecall, and their names.
    function _parts() internal view returns (address[2] memory code, string[2] memory names) {
        code = [address(sizeExtension), address(sizeWindDown)];
        names = ["ExtensionSize", "WindDownSize"];
    }

    function _signatures(string memory name) internal view returns (string[] memory) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        return vm.parseJsonKeys(json, ".methodIdentifiers");
    }

    /// @dev The selector and enough zeros for any arguments.
    function _call(address target, string memory signature)
        internal
        returns (bool ok, bytes memory result)
    {
        bytes memory data = abi.encodePacked(bytes4(keccak256(bytes(signature))), new bytes(512));
        (ok, result) = target.call(data);
    }

    function _isNotVault(bytes memory result) internal pure returns (bool) {
        return
            keccak256(result) == keccak256(abi.encodeWithSelector(IVaultErrors.NotVault.selector));
    }

    // ---------------------------------------------------------------- calls

    function test_everyDirectCallFails() public {
        (address[2] memory code, string[2] memory names) = _parts();
        for (uint256 p; p < code.length; ++p) {
            string[] memory signatures = _signatures(names[p]);
            assertGt(signatures.length, 20);
            for (uint256 i; i < signatures.length; ++i) {
                if (keccak256(bytes(signatures[i])) == keccak256(bytes(NOT_GUARDED))) continue;
                (bool ok, bytes memory result) = _call(code[p], signatures[i]);
                assertFalse(ok, signatures[i]);
                assertTrue(_isNotVault(result), signatures[i]);
            }
        }
    }

    function test_everyCallThroughTheVaultPasses() public {
        (, string[2] memory names) = _parts();
        for (uint256 p; p < names.length; ++p) {
            string[] memory signatures = _signatures(names[p]);
            for (uint256 i; i < signatures.length; ++i) {
                (, bytes memory result) = _call(sizeVault, signatures[i]);
                assertFalse(_isNotVault(result), signatures[i]);
            }
        }
    }

    function test_borrowedCodeFails() public {
        Borrower borrower = new Borrower();
        (address[2] memory code, string[2] memory names) = _parts();
        for (uint256 p; p < code.length; ++p) {
            string[] memory signatures = _signatures(names[p]);
            for (uint256 i; i < signatures.length; ++i) {
                if (keccak256(bytes(signatures[i])) == keccak256(bytes(NOT_GUARDED))) continue;
                bytes memory data =
                    abi.encodePacked(bytes4(keccak256(bytes(signatures[i]))), new bytes(512));
                (bool ok, bytes memory result) =
                    address(borrower).call(abi.encodeCall(borrower.borrow, (code[p], data)));
                assertFalse(ok, signatures[i]);
                assertTrue(_isNotVault(result), signatures[i]);
            }
        }
    }

    /// @dev Only the token and the fingerprint are in two of them: the vault answers them, and the other
    /// code refuses them. The vault runs the fingerprint of the other code itself, to compare.
    function test_noFunctionIsInTwo() public view {
        assertEq(_shared("VaultSize", "ExtensionSize"), 14);
        assertEq(_shared("VaultSize", "WindDownSize"), 14);
        assertEq(_shared("ExtensionSize", "WindDownSize"), 14);
    }

    function _shared(string memory first, string memory second)
        internal
        view
        returns (uint256 shared)
    {
        string[] memory a = _signatures(first);
        string[] memory b = _signatures(second);
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (keccak256(bytes(a[i])) != keccak256(bytes(b[j]))) continue;
                ++shared;
                assertTrue(_isShared(a[i]), a[i]);
            }
        }
    }

    /// @dev Every function of the wind-down reaches its code. The extension does not have them, so there
    /// they would fail without a reason.
    function test_windDownRunsItsOwnCode() public {
        string[] memory signatures = _signatures("WindDownSize");
        uint256 own;
        for (uint256 i; i < signatures.length; ++i) {
            if (_isShared(signatures[i])) continue;
            ++own;
            (bool ok, bytes memory result) = _call(sizeVault, signatures[i]);
            assertTrue(ok || result.length != 0, signatures[i]);
            (ok, result) = _call(address(sizeExtension), signatures[i]);
            assertFalse(ok, signatures[i]);
            assertEq(result.length, 0, signatures[i]);
        }
        assertEq(own, 7);
    }

    function _isShared(string memory signature) internal pure returns (bool) {
        bytes32 s = keccak256(bytes(signature));
        string[14] memory token = [
            "name()",
            "symbol()",
            "decimals()",
            "totalSupply()",
            "balanceOf(address)",
            "allowance(address,address)",
            "transfer(address,uint256)",
            "approve(address,uint256)",
            "transferFrom(address,address,uint256)",
            "permit(address,address,uint256,uint256,uint8,bytes32,bytes32)",
            "nonces(address)",
            "DOMAIN_SEPARATOR()",
            "eip712Domain()",
            "fingerprint()"
        ];
        for (uint256 i; i < token.length; ++i) {
            if (s == keccak256(bytes(token[i]))) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------- data

    /// @dev The extension writes the data of the vault, emits from its address, and keeps nothing.
    function test_extensionChangesTheVault() public {
        address extension = vaultExtension;
        usdg.mint(admin, terms.seedDeposit);
        vm.startPrank(admin);
        usdg.approve(address(vault), terms.seedDeposit);
        vm.record();
        vm.expectEmit(address(vault));
        emit IVaultEvents.CollateralDeposited(terms.seedCollateral, terms.seedCollateral);
        vault.seed();
        vm.stopPrank();

        (, bytes32[] memory written) = vm.accesses(extension);
        assertEq(written.length, 0, "extension storage");
        (, written) = vm.accesses(address(vault));
        assertGt(written.length, 0, "vault storage");
        // Read by the code of the vault itself.
        assertEq(vault.seededAt(), vm.getBlockTimestamp());
        assertEq(vault.book().collateral, int256(uint256(terms.seedCollateral)));
        assertEq(vault.totalSupply(), uint256(terms.seedDeposit) * 1e12);
        assertEq(usdg.balanceOf(extension), 0);
    }

    /// @dev Written by the code of the vault, read by the code of the extension.
    function test_extensionReadsTheVault() public {
        vault.setGoodPrice(1600e8);
        vault.setRoundBooks(vault.book(), vault.book(), 7);
        vault.mint(admin, 100);
        assertEq(vault.effectiveSupply(), 93);

        // The price that the harness of the vault set, in the storage of the hooks.
        usdg.mint(admin, terms.seedDeposit);
        vm.startPrank(admin);
        usdg.approve(address(vault), terms.seedDeposit);
        Book memory b;
        b.collateral = int256(uint256(terms.seedCollateral));
        b.capitalCash = terms.seedDeposit - terms.seedCollateral;
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, 0, 93 + uint256(terms.seedDeposit) * 1e12, 1600e8);
        vault.seed();
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- storage

    /// @dev Name, slot, offset and type of every variable in storage, and every type in full: the fields
    /// of structs, the keys and values of mappings, and the elements of arrays.
    function _layout(string memory name) internal view returns (bytes memory out) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        string memory at = ".storageLayout.storage";
        string[] memory types = _list(json, at, "type");
        out = _variables(json, at, types);
        for (uint256 i; i < types.length; ++i) {
            out = abi.encode(out, _type(json, types[i]));
        }
    }

    function _variables(string memory json, string memory at, string[] memory types)
        internal
        pure
        returns (bytes memory)
    {
        string[] memory withoutIds = new string[](types.length);
        for (uint256 i; i < types.length; ++i) {
            withoutIds[i] = _withoutIds(types[i]);
        }
        return abi.encode(
            _list(json, at, "label"),
            _list(json, at, "slot"),
            abi.decode(vm.parseJson(json, string.concat(at, "[*].offset")), (uint256[])),
            withoutIds
        );
    }

    function _type(string memory json, string memory id) internal view returns (bytes memory out) {
        string memory at = string.concat(".storageLayout.types['", id, "']");
        out = abi.encode(
            vm.parseJsonString(json, string.concat(at, ".label")),
            vm.parseJsonString(json, string.concat(at, ".encoding")),
            vm.parseJsonString(json, string.concat(at, ".numberOfBytes"))
        );
        string memory members = string.concat(at, ".members");
        if (vm.keyExistsJson(json, members)) {
            string[] memory types = _list(json, members, "type");
            out = abi.encode(out, _variables(json, members, types));
            for (uint256 i; i < types.length; ++i) {
                out = abi.encode(out, _type(json, types[i]));
            }
        }
        string[3] memory inner = ["key", "value", "base"];
        for (uint256 i; i < inner.length; ++i) {
            string memory path = string.concat(at, ".", inner[i]);
            if (vm.keyExistsJson(json, path)) {
                out = abi.encode(out, _type(json, vm.parseJsonString(json, path)));
            }
        }
    }

    function _list(string memory json, string memory at, string memory key)
        internal
        pure
        returns (string[] memory)
    {
        return abi.decode(vm.parseJson(json, string.concat(at, "[*].", key)), (string[]));
    }

    /// @dev A type names a struct, enum or contract with a number of the compiler run, which can differ
    /// between two artifacts after a partial build: `t_struct(VaultState)123_storage`. Other numbers, such
    /// as the length in `t_array(t_uint256)3_storage`, stay.
    function _withoutIds(string memory type_) internal pure returns (string memory) {
        bytes memory from = bytes(type_);
        bytes memory to = new bytes(from.length);
        // Positions of the open brackets.
        uint256[] memory opens = new uint256[](from.length);
        uint256 depth;
        uint256 n;
        bool afterName;
        for (uint256 j; j < from.length; ++j) {
            bool digit = from[j] >= "0" && from[j] <= "9";
            if (afterName && digit) continue;
            afterName = false;
            if (from[j] == "(") {
                opens[depth++] = j;
            } else if (from[j] == ")") {
                uint256 open = opens[--depth];
                afterName = _endsWith(from, open, "t_struct") || _endsWith(from, open, "t_enum")
                    || _endsWith(from, open, "t_contract");
            }
            to[n++] = from[j];
        }
        assembly {
            mstore(to, n)
        }
        return string(to);
    }

    /// @dev `text` before position `end` ends with `suffix`.
    function _endsWith(bytes memory text, uint256 end, string memory suffix)
        internal
        pure
        returns (bool)
    {
        bytes memory s = bytes(suffix);
        if (end < s.length) return false;
        for (uint256 i; i < s.length; ++i) {
            if (text[end - s.length + i] != s[i]) return false;
        }
        return true;
    }

    function test_withoutIds() public pure {
        assertEq(_withoutIds("t_struct(VaultState)68286_storage"), "t_struct(VaultState)_storage");
        assertEq(
            _withoutIds("t_mapping(t_uint256,t_struct(Command)123_storage)"),
            "t_mapping(t_uint256,t_struct(Command)_storage)"
        );
        assertEq(_withoutIds("t_array(t_uint256)3_storage"), "t_array(t_uint256)3_storage");
        assertEq(_withoutIds("t_enum(Status)42"), "t_enum(Status)");
        assertEq(
            _withoutIds("t_array(t_struct(Book)12_storage)3_storage"),
            "t_array(t_struct(Book)_storage)3_storage"
        );
    }

    /// @dev Everything is in the slots of ERC-7201, which all contracts compute the same way.
    function test_noStorageOutsideTheNamespaces() public view {
        string[3] memory names = ["VaultSize", "ExtensionSize", "WindDownSize"];
        for (uint256 i; i < names.length; ++i) {
            string memory json =
                vm.readFile(string.concat("out/", names[i], ".sol/", names[i], ".json"));
            bytes memory storage_ = vm.parseJson(json, ".storageLayout.storage");
            assertEq(abi.decode(storage_, (string[])).length, 0, names[i]);
        }
    }

    function test_sameStorageInTests() public view {
        assertEq(_layout("VaultHarness"), _layout("ExtensionHarness"));
        assertEq(_layout("VaultHarness"), _layout("WindDownHarness"));
    }

    // ---------------------------------------------------------------- deployment

    function _deployExtension(VaultAddresses memory a, address vaultAddress)
        internal
        returns (address)
    {
        return address(new ExtensionSize(a, vaultAddress));
    }

    function _deployWindDown(VaultAddresses memory a, address vaultAddress)
        internal
        returns (address)
    {
        return address(new WindDownSize(a, vaultAddress));
    }

    /// @dev The proxy after the other code and the implementation that are created next.
    function _proxyAfterNext() internal view returns (address) {
        return _proxyAfter(2);
    }

    /// @dev The proxy after `created` contracts and the implementation.
    function _proxyAfter(uint256 created) internal view returns (address) {
        return vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + created + 1);
    }

    /// @dev The vault refuses to start with `wrong`, one of its other two contracts of code.
    function _refused(VaultAddresses memory a, address extension, address windDown, address wrong)
        internal
    {
        address implementation = address(new VaultSize(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongExtension.selector, wrong));
        _proxy(implementation);
    }

    /// @dev Built with other values, here another GedhoControl.
    function test_codeWithOtherValues() public {
        VaultAddresses memory a = _addresses();
        VaultAddresses memory other = _addresses();
        other.control = IGedhoControl(stranger);
        address proxy = _proxyAfterNext();
        address extension = _deployExtension(other, proxy);
        _refused(a, extension, _deployWindDown(a, proxy), extension);

        proxy = _proxyAfterNext();
        extension = _deployExtension(a, proxy);
        address windDown = _deployWindDown(other, proxy);
        _refused(a, extension, windDown, windDown);
    }

    /// @dev The numbers come from the market, so another market has other numbers.
    function test_codeOfAnotherMarket() public {
        VaultAddresses memory a = _addresses();
        VaultAddresses memory other = _addresses();
        terms.seedDeposit += 1;
        other.market = _newMarket();
        address proxy = _proxyAfterNext();
        address extension = _deployExtension(other, proxy);
        _refused(a, extension, _deployWindDown(a, proxy), extension);

        proxy = _proxyAfterNext();
        extension = _deployExtension(a, proxy);
        address windDown = _deployWindDown(other, proxy);
        _refused(a, extension, windDown, windDown);
    }

    function test_codeOfAnotherVault() public {
        VaultAddresses memory a = _addresses();
        address other = makeAddr("gedho.otherVault");
        address proxy = _proxyAfterNext();
        address extension = _deployExtension(a, other);
        _refused(a, extension, _deployWindDown(a, proxy), extension);

        proxy = _proxyAfterNext();
        extension = _deployExtension(a, proxy);
        address windDown = _deployWindDown(a, other);
        _refused(a, extension, windDown, windDown);
    }

    function test_codeWithoutCode() public {
        VaultAddresses memory a = _addresses();
        address none = makeAddr("gedho.noCode");
        _refused(a, none, _deployWindDown(a, _proxyAfter(1)), none);
        _refused(a, _deployExtension(a, _proxyAfter(1)), none, none);
    }
}
