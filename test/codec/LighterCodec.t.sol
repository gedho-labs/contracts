// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {LighterCodec} from "../../src/codec/LighterCodec.sol";
import {
    IGedhoAccess,
    IGedhoControl,
    IGedhoUpgradeable
} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {LighterCommands} from "../../src/libraries/LighterCommands.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockToken} from "../mocks/MockToken.sol";

contract LighterCodecV2 is LighterCodec {
    constructor(IGedhoMarket market_, address target_, IGedhoControl control)
        LighterCodec(market_, target_, control)
    {}

    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice The commands of Dokumen Teknis 10.1 that have no receiver, and the upgrade of the codec.
contract LighterCodecTest is MarketSetup {
    GedhoMarket internal market;
    ILighterCodec internal codec;
    address internal lighter = makeAddr("gedho.lighter");

    function setUp() public {
        vm.warp(1_796_000_400);
        _deployControl();
        _prepareTerms(new MockToken("USDG", 6), 1600e8);
        market = _newMarket();
        codec = ILighterCodec(_proxy(lighter));
    }

    function test_commandsMatchTheLighterInterface() public view {
        uint48 account = 7;
        assertEq(
            codec.cancelAllOrders(account), abi.encodeCall(IZkLighter.cancelAllOrders, (account))
        );
        assertEq(
            codec.withdraw(account, 5e6),
            abi.encodeCall(IZkLighter.withdraw, (account, 3, 0, uint64(5e6)))
        );
        // 1600.01 USD with 8 decimals rounds up to 1600.01 with 2 decimals: 160001.
        assertEq(
            codec.closeShort(account, 0.0001e18, 1600.01e8),
            abi.encodeCall(IZkLighter.createOrder, (account, 0, 1, 160_001, 0, 1))
        );
        bytes memory key = _key();
        assertEq(
            codec.setApiKey(account, 4, key),
            abi.encodeCall(IZkLighter.changePubKey, (account, 4, key))
        );
        assertEq(
            codec.removeApiKey(account, 4),
            abi.encodeCall(IZkLighter.changePubKey, (account, 4, LighterCommands.ownerlessKey()))
        );
    }

    function test_wholeShortAndPriceStep() public view {
        assertEq(
            codec.closeShort(9, 0, 1), abi.encodeCall(IZkLighter.createOrder, (9, 0, 0, 1, 0, 1))
        );
    }

    function test_valuesThatDoNotFit() public {
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.closeShort(1, 1, 1e8);
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.closeShort(1, 0.0001e18, 0);
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.withdraw(1, 0);
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.withdraw(1, 2 ** 60);
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.setApiKey(1, 4, new bytes(40));
        vm.expectRevert(ILighterCodec.ValueOutOfRange.selector);
        codec.setApiKey(1, 255, _key());
    }

    function test_ownerlessKeyIsNotZeroAndFits() public pure {
        bytes memory key = LighterCommands.ownerlessKey();
        assertEq(key.length, 40);
        bool zero = true;
        for (uint256 i; i < 40; ++i) {
            if (key[i] != 0) zero = false;
        }
        assertFalse(zero);
    }

    function test_upgradeKeepsTheMarketAndTheTarget() public {
        address next = address(new LighterCodecV2(market, lighter, control));
        _throughTimelock(
            timelock72, address(codec), abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (next, ""))
        );
        assertEq(IGedhoUpgradeable(address(codec)).version(), 2);
        assertEq(address(codec.market()), address(market));
        assertEq(codec.target(), lighter);
    }

    function test_otherValuesAreRefused() public {
        address other = address(new LighterCodecV2(market, address(1), control));
        vm.prank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        UUPSUpgradeable(address(codec)).upgradeToAndCall(other, "");
    }

    function test_onlyThe72HourTimelockUpgrades() public {
        address next = address(new LighterCodecV2(market, lighter, control));
        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(codec)).upgradeToAndCall(next, "");
    }

    function test_initializeOnlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        codec.initialize();
    }

    function _proxy(address target) private returns (address) {
        address implementation = address(new LighterCodec(market, target, control));
        return
            address(new ERC1967Proxy(implementation, abi.encodeCall(ILighterCodec.initialize, ())));
    }

    function _key() private pure returns (bytes memory key) {
        key = new bytes(40);
        key[0] = 0x01;
    }
}
