// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {
    ERC20Upgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {IVaultHarness, VaultHarness} from "../vault/VaultHarness.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Calls another contract when it is told to.
abstract contract Calling {
    address private _target;
    bytes private _data;

    function arm(address target, bytes calldata data) external {
        (_target, _data) = (target, data);
    }

    function _callTarget() internal {
        if (_target == address(0)) return;
        (bool ok, bytes memory reason) = _target.call(_data);
        if (!ok) {
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
    }
}

/// @notice Calls while it is moved.
contract CallingUsdg is MockToken("USDG", 6), Calling {
    function transfer(address to, uint256 amount) public override returns (bool) {
        _callTarget();
        return super.transfer(to, amount);
    }
}

/// @notice Vault that calls while its FV is moved and while it pays a series.
contract CallingVault is VaultHarness, Calling {
    constructor(VaultAddresses memory a, address extension, address windDown)
        VaultHarness(a, extension, windDown)
    {}

    function _needReset() internal override {
        _callTarget();
        super._needReset();
    }

    function transfer(address to, uint256 amount)
        public
        override(ERC20Upgradeable, IERC20)
        returns (bool)
    {
        _callTarget();
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount)
        public
        override(ERC20Upgradeable, IERC20)
        returns (bool)
    {
        _callTarget();
        return super.transferFrom(from, to, amount);
    }
}

contract SeriesReentrancyTest is SeriesSetup {
    function _newVault(VaultAddresses memory a) internal override returns (IVaultHarness) {
        (address extension, address windDown) = _newCode(a);
        return _proxy(address(new CallingVault(a, extension, windDown)));
    }

    function _newUsdg() internal override returns (MockToken) {
        return new CallingUsdg();
    }

    function setUp() public override {
        super.setUp();
        _openAt(1e18);
        _split(alice, 100e18);
    }

    function test_whileSplitting() public {
        _check(abi.encodeCall(IGedhoSeries.split, (1e18, alice)));
    }

    function test_whileMerging() public {
        _check(abi.encodeCall(IGedhoSeries.merge, (1e18, alice)));
    }

    function test_whileRedeemingFix() public {
        _settle();
        _check(abi.encodeCall(IGedhoSeries.redeemFix, (1, 1e18, alice)));
    }

    function test_whileRedeemingYield() public {
        _settle();
        _checkWith(address(usdg), abi.encodeCall(IGedhoSeries.redeemYield, (1, 1e18, alice)));
    }

    /// @dev Before the payment, and while it is sent.
    function test_whileSettling() public {
        _setMoney(10_020e6, 40.08e6, 0);
        vault.setFundingIndex(0.004e18);
        _mature();
        _check(abi.encodeCall(IGedhoSeries.settle, ()));
        Calling(address(vault)).arm(address(0), "");
        _checkWith(address(usdg), abi.encodeCall(IGedhoSeries.settle, ()));
        Calling(address(usdg)).arm(address(0), "");
        series.settle();
        assertEq(series.seriesInfo(1).yieldUsdgFunded, 0.4e6);
    }

    function _settle() private {
        _mature();
        series.settle();
    }

    function _check(bytes memory data) private {
        _checkWith(address(vault), data);
    }

    function _checkWith(address caller, bytes memory data) private {
        bytes[6] memory calls = [
            abi.encodeCall(IGedhoSeries.openSeries, ()),
            abi.encodeCall(IGedhoSeries.split, (1e18, address(vault))),
            abi.encodeCall(IGedhoSeries.merge, (1e18, address(vault))),
            abi.encodeCall(IGedhoSeries.settle, ()),
            abi.encodeCall(IGedhoSeries.redeemYield, (1, 1e18, address(vault))),
            abi.encodeCall(IGedhoSeries.redeemFix, (1, 1e18, address(vault)))
        ];
        for (uint256 i; i < calls.length; ++i) {
            Calling(caller).arm(address(series), calls[i]);
            vm.prank(alice);
            (bool ok, bytes memory reason) = address(series).call(data);
            assertFalse(ok);
            assertEq(bytes4(reason), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        }
    }
}
