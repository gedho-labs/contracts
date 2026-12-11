// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IVaultExtension, IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {Status} from "../../src/types/GedhoTypes.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Calls the vault again while the vault calls it.
contract Caller {
    function call(address vault, bytes calldata data) external {
        (bool ok, bytes memory reason) = vault.call(data);
        if (!ok) {
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
    }
}

/// @notice Token that calls the vault while it is moved or allowed, and keeps why that failed. It does
/// not fail itself, because the vault survives a failure of Lighter.
contract CallingToken is MockToken {
    address private _vault;
    bytes private _data;
    bytes public reason;
    bool public called;
    bool public allowed;

    constructor() MockToken("USDG", 6) {}

    function arm(address vault, bytes calldata data) external {
        (_vault, _data) = (vault, data);
    }

    function approve(address spender, uint256 amount) public override returns (bool) {
        _call();
        return super.approve(spender, amount);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _call();
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _call();
        return super.transferFrom(from, to, amount);
    }

    function _call() private {
        if (_vault == address(0)) return;
        called = true;
        (bool ok, bytes memory why) = _vault.call(_data);
        if (ok) allowed = true;
        else reason = why;
    }
}

contract VaultReentrancyTest is VaultSetup {
    bytes4 internal constant REENTRANT =
        ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector;
    uint64 internal constant HOUR = 1_796_000_400;

    CallingToken internal token;

    function setUp() public override {
        token = new CallingToken();
        super.setUp();
        _seed();
        usdg.mint(address(lighter), 1e9);
    }

    function _newUsdg() internal view override returns (MockToken) {
        return token;
    }

    function _calls() private pure returns (bytes[5] memory) {
        return [
            abi.encodeCall(IVaultExtension.seed, ()),
            abi.encodeCall(IVaultExtension.depositCollateral, ()),
            abi.encodeCall(IVaultExtension.sweepFunding, ()),
            abi.encodeCall(IVaultExtension.collect, ()),
            abi.encodeCall(IVaultMain.settleSeries, (1, 0))
        ];
    }

    function test_whileDepositing() public {
        _check(abi.encodeCall(IVaultExtension.depositCollateral, ()));
    }

    function test_whileCollecting() public {
        usdg.mint(stranger, 100e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 100e6);
        lighter.gift(vault.lighterAccount(), 100e6);
        vm.stopPrank();
        vault.applyFunding(HOUR, 5e6);
        vault.sweepFunding();
        lighter.processAll();
        lighter.finishWithdrawals(address(vault));
        _check(abi.encodeCall(IVaultExtension.collect, ()));
    }

    function test_whileSettling() public {
        address series = makeAddr("gedho.series");
        vm.mockCall(series, abi.encodeCall(IGedhoSeries.fundSeries, (1, 5e6)), "");
        vault.mint(series, 100e18);
        vault.setGoodPrice(1600e8);
        vault.setBaseStatus(Status.Normal);
        vault.applyFunding(HOUR, 5e6);
        _checkFrom(series, abi.encodeCall(IVaultMain.settleSeries, (1, 5e6)));
    }

    function test_whileSweeping() public {
        vault.applyFunding(HOUR, 5e6);
        Caller caller = new Caller();
        codec.setTarget(address(caller));
        bytes[5] memory calls = _calls();
        for (uint256 i = 1; i < calls.length; ++i) {
            bytes memory data = abi.encodeCall(Caller.call, (address(vault), calls[i]));
            vm.mockCall(
                address(codec),
                abi.encodeCall(codec.withdraw, (vault.lighterAccount(), 5e6)),
                abi.encode(data)
            );
            vm.expectRevert(REENTRANT);
            vault.sweepFunding();
        }
    }

    /// @dev Before the first deposit, so that nothing else refuses the call.
    function test_whileSeeding() public {
        super.setUp();
        usdg.mint(admin, 20e6);
        vm.prank(admin);
        usdg.approve(address(vault), 20e6);
        token.arm(address(vault), abi.encodeCall(IVaultExtension.collect, ()));
        vm.prank(admin);
        vault.seed();
        _requireRefused();
    }

    function _check(bytes memory data) private {
        _checkFrom(address(this), data);
    }

    function _checkFrom(address caller, bytes memory data) private {
        bytes[5] memory calls = _calls();
        for (uint256 i = 1; i < calls.length; ++i) {
            uint256 before = vm.snapshotState();
            token.arm(address(vault), calls[i]);
            vm.prank(caller);
            (bool ok,) = address(vault).call(data);
            assertTrue(ok);
            _requireRefused();
            vm.revertToState(before);
        }
    }

    function _requireRefused() private view {
        assertTrue(token.called(), "the vault did not call the token");
        assertFalse(token.allowed(), "a call into the vault went through");
        assertEq(bytes4(token.reason()), REENTRANT);
    }
}
