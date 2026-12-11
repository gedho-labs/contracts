// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice No function of the second and third code of the vault pays its caller or an address the
/// caller names, whoever calls it: money only goes to Lighter for the vault, to the pool of the market,
/// or back to the vault. Every function is called by every role and a stranger: at rest, after a rise
/// that allows the guard and the emergency exit, and in the wind-down.
contract VaultNoFundPathTest is VaultPositionSetup {
    address internal holder = makeAddr("gedho.holder");

    /// @dev Calls of each signature that changed the vault or sent Lighter a request.
    mapping(string signature => uint256) internal ran;

    function _callers() internal view returns (address[7] memory) {
        return [
            admin,
            guardian,
            address(timelock24),
            address(timelock72),
            address(timelock7d),
            operator,
            stranger
        ];
    }

    function _signatures(string memory name) internal view returns (string[] memory) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        return vm.parseJsonKeys(json, ".methodIdentifiers");
    }

    // ---------------------------------------------------------------- calldata

    /// @dev Types between the brackets of a signature without tuples.
    function _types(string memory signature) internal pure returns (string[] memory) {
        bytes memory s = bytes(signature);
        uint256 open;
        while (s[open] != "(") ++open;
        if (s[open + 1] == ")") return new string[](0);
        string memory inside = string(_slice(s, open + 1, s.length - 1));
        return vm.split(inside, ",");
    }

    function _slice(bytes memory s, uint256 from, uint256 to)
        internal
        pure
        returns (bytes memory r)
    {
        r = new bytes(to - from);
        for (uint256 i; i < r.length; ++i) {
            r[i] = s[from + i];
        }
    }

    /// @dev Each address is `who` and bytes are empty. A number is `number` cut to its size. With
    /// `fitting`, an account is the account of the vault and an amount is from 1 to a million USDG.
    function _calldata(string memory signature, address who, uint256 number, bool fitting)
        internal
        view
        returns (bytes memory data)
    {
        string[] memory types = _types(signature);
        bytes memory heads;
        bytes memory tails;
        for (uint256 i; i < types.length; ++i) {
            bytes32 t = keccak256(bytes(types[i]));
            if (t == keccak256("address")) {
                heads = abi.encodePacked(heads, uint256(uint160(who)));
            } else if (t == keccak256("bytes")) {
                heads = abi.encodePacked(heads, types.length * 32 + tails.length);
                tails = abi.encodePacked(tails, uint256(0));
            } else if (t == keccak256("bytes32")) {
                heads = abi.encodePacked(heads, bytes32(number));
            } else {
                uint256 bits =
                    vm.parseUint(string(_slice(bytes(types[i]), 4, bytes(types[i]).length)));
                uint256 cut = bits == 256 ? number : number % (1 << bits);
                if (fitting && bits == 48) cut = vault.lighterAccount();
                if (fitting && bits == 256) cut = 1 + number % 1e12;
                heads = abi.encodePacked(heads, cut);
            }
        }
        data = abi.encodePacked(bytes4(keccak256(bytes(signature))), heads, tails);
    }

    // ---------------------------------------------------------------- money

    /// @dev Everything an address holds that the vault could pay it.
    function _wealth(address account) internal view returns (uint256[5] memory w) {
        uint48 index = lighter.addressToAccountIndex(account);
        int256 atLighter = index == 0 ? int256(0) : lighter.value(index);
        w = [
            usdg.balanceOf(account),
            asset.balanceOf(account),
            vault.balanceOf(account),
            lighter.getPendingBalance(account, P.LIGHTER_ASSET_USDG),
            atLighter > 0 ? uint256(atLighter) : 0
        ];
    }

    function _assertNoGain(address account, uint256[5] memory before, string memory what)
        internal
        view
    {
        uint256[5] memory afterwards = _wealth(account);
        for (uint256 k; k < 5; ++k) {
            assertLe(afterwards[k], before[k], string.concat(what, " ", Strings.toString(k)));
        }
    }

    /// @dev Each call alone, so that one call does not prepare another. Once with `who` and any number,
    /// once with the operator and fitting numbers.
    function _callAll(string memory name, address who, uint256 number) internal {
        string[] memory signatures = _signatures(name);
        address[7] memory callers = _callers();
        for (uint256 i; i < signatures.length; ++i) {
            for (uint256 c; c < callers.length; ++c) {
                bytes[2] memory data = [
                    _calldata(signatures[i], who, number, false),
                    _calldata(signatures[i], operator, number, true)
                ];
                address[2] memory named = [who, operator];
                for (uint256 n; n < 2; ++n) {
                    if (_callOne(callers[c], named[n], data[n], signatures[i])) {
                        ++ran[signatures[i]];
                    }
                }
            }
        }
    }

    /// @dev True when the call changed the vault or sent Lighter a request. The count is kept by the
    /// caller, because the state of the test goes back with the snapshot.
    function _callOne(address caller, address named, bytes memory data, string memory signature)
        internal
        returns (bool changed)
    {
        uint256 snapshot = vm.snapshotState();
        uint256[5] memory callerBefore = _wealth(caller);
        uint256[5] memory namedBefore = _wealth(named);
        vm.record();
        vm.prank(caller);
        (bool ok,) = address(vault).call(data);
        (, bytes32[] memory vaultWrites) = vm.accesses(address(vault));
        (, bytes32[] memory lighterWrites) = vm.accesses(address(lighter));
        changed = ok && vaultWrites.length + lighterWrites.length != 0;
        lighter.processAll();
        _assertNoGain(caller, callerBefore, signature);
        _assertNoGain(named, namedBefore, signature);
        vm.revertToState(snapshot);
    }

    /// @dev Every function, called by every role and a stranger.
    function _sweep(address who, uint256 number) internal {
        vm.assume(who != address(0) && who.code.length == 0);
        vm.assume(who != holder && who != treasury && who != P.DEAD);
        // USDG in the vault that no book counts.
        usdg.mint(address(vault), 1000e6);
        lighter.processAll();
        _callAll("ExtensionSize", who, number);
        _callAll("WindDownSize", who, number);
    }

    /// @dev These functions really ran in the sweep, so the checks above saw their paths.
    function _assertRan(string[4] memory signatures) internal view {
        for (uint256 i; i < signatures.length; ++i) {
            if (bytes(signatures[i]).length == 0) continue;
            assertGt(ran[signatures[i]], 0, signatures[i]);
        }
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_atRest(address who, uint256 number) public {
        _sweep(who, number);
        _assertRan(["closeAll()", "revokeOperator(address)", "collect()", "prepareReset()"]);
    }

    /// @dev No report for two hours, and the price far above the guard and the emergency exit.
    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_afterARise(address who, uint256 number) public {
        vm.warp(HOUR + 2 hours + 1);
        _move(2400);
        _sweep(who, number);
        _assertRan(["guard(uint80)", "emergencyExit()", "closeAll()", ""]);
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_inTheWindDown(address who, uint256 number) public {
        vm.warp(vault.seededAt() / 1 hours * 1 hours + P.WIND_DOWN_AFTER + 1);
        vm.prank(stranger);
        vault.startWindDown();
        _sweep(who, number);
        _assertRan(
            [
                "windDownClose(uint48)",
                "windDownWithdraw(uint48,uint256)",
                "windDownDistribute()",
                ""
            ]
        );
    }
}
