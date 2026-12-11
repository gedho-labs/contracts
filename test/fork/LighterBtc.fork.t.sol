// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {LighterCodecForkTest} from "./LighterCodec.fork.t.sol";

/// @notice The Lighter commands of the BTC market on the live Lighter contract: market 1, sizes in
/// lots of 0.00001 BTC, prices in steps of 0.1 USD.
contract LighterBtcForkTest is LighterCodecForkTest {
    uint48 internal constant SMALLEST_ORDER_LOTS = 20;

    function _file() internal pure override returns (string memory) {
        return "markets/BTC.json";
    }

    function _worstPrice() internal pure override returns (uint256) {
        return 100_000e8;
    }

    function test_codecIsForTheBtcMarket() public view {
        assertEq(codec.market().label(), "BTC");
        assertEq(codec.market().shortLot(), 1000);
    }

    function test_smallestOrderOfLighter() public {
        uint48 account = vault.lighterAccount();
        bytes memory data = codec.closeShort(account, 0.0002e8, 47_400e8);
        assertEq(data, abi.encodeCall(IZkLighter.createOrder, (account, 1, 20, 474_000, 0, 1)));
        _command(data);
    }

    function test_wholeShortAndPriceStep() public view {
        uint48 account = vault.lighterAccount();
        assertEq(
            codec.closeShort(account, 0, 47_400.01e8),
            abi.encodeCall(IZkLighter.createOrder, (account, 1, 0, 474_001, 0, 1))
        );
        assertEq(
            codec.closeShort(account, SMALLEST_ORDER_LOTS * 1000, 47_400e8),
            abi.encodeCall(IZkLighter.createOrder, (account, 1, SMALLEST_ORDER_LOTS, 474_000, 0, 1))
        );
    }
}
