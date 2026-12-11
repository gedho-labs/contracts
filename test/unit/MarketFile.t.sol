// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";

contract Reader {
    function read(string memory path) external view returns (MarketTerms memory) {
        return MarketFile.read(path);
    }

    function parse(string memory json) external pure returns (MarketTerms memory) {
        return MarketFile.parse(json);
    }
}

/// @notice A file that does not fit the terms is refused, never cut to size.
contract MarketFileTest is Test {
    Reader internal reader;
    string internal json;

    function setUp() public {
        reader = new Reader();
        json = vm.readFile("test/fixtures/TEST8.json");
    }

    /// @dev Every value of this file differs from its neighbours, so that no two keys can be mixed up.
    function test_everyValueOfAFile() public view {
        MarketTerms memory t = reader.read("test/fixtures/TEST8.json");
        assertEq(t.label, "TST");
        assertEq(t.asset, address(0xa1));
        assertEq(t.priceFeed, address(0xa2));
        assertEq(t.pool, address(0xa3));
        assertEq(t.lighterMarket, 7);
        assertEq(t.lighterSizeDecimals, 4);
        assertEq(t.lighterPriceDecimals, 2);
        assertEq(t.maintenanceMarginBps, 500);
        assertEq(t.fundingLimitHour, 0.0002e18);
        assertEq(t.fundingLimitDay, 0.0012e18);
        assertEq(t.fundingLimitMonth, 0.024e18);
        assertEq(t.positionTolerance, 500_000);
        assertEq(t.fillPriceToleranceBps, 200);
        assertEq(t.liquidationMarginBps, 800);
        assertEq(t.maxPriceAge, 90_000);
        assertEq(t.twapToleranceBps, 150);
        assertEq(t.swapToleranceBps, 250);
        assertEq(t.contractOrderToleranceBps, 600);
        assertEq(t.adjustRiseBps, 2000);
        assertEq(t.guardRiseBps, 3100);
        assertEq(t.emergencyRiseBps, 4200);
        assertEq(t.seedDeposit, 20e6);
        assertEq(t.seedCollateral, 6e6);
        assertEq(t.minDeposit, 100e6);
        assertEq(t.yieldPoolStartPrice, 0.008e6);
    }

    /// @dev The numbers in the order of the struct, after the label and three addresses.
    function _numbers() private pure returns (string[21] memory) {
        return [
            "lighterMarket",
            "lighterSizeDecimals",
            "lighterPriceDecimals",
            "maintenanceMarginBps",
            "fundingLimitHour",
            "fundingLimitDay",
            "fundingLimitMonth",
            "positionTolerance",
            "fillPriceToleranceBps",
            "liquidationMarginBps",
            "maxPriceAge",
            "twapToleranceBps",
            "swapToleranceBps",
            "contractOrderToleranceBps",
            "adjustRiseBps",
            "guardRiseBps",
            "emergencyRiseBps",
            "seedDeposit",
            "seedCollateral",
            "minDeposit",
            "yieldPoolStartPrice"
        ];
    }

    /// @dev The largest number is taken as it is, and one more is refused.
    function test_largestNumberOfEachSize() public {
        string[21] memory names = _numbers();
        uint256[21] memory bits = [
            uint256(16),
            8,
            8,
            16,
            64,
            64,
            64,
            128,
            16,
            16,
            32,
            16,
            16,
            16,
            16,
            16,
            16,
            64,
            64,
            64,
            64
        ];
        for (uint256 i; i < names.length; ++i) {
            string memory key = string.concat(".", names[i]);
            MarketTerms memory t = reader.parse(_with(key, 2 ** bits[i] - 1));
            assertEq(_word(t, 4 + i), 2 ** bits[i] - 1, key);
            string memory larger = _with(key, 2 ** bits[i]);
            vm.expectRevert(bytes(string.concat("too large: ", key)));
            reader.parse(larger);
        }
    }

    /// @dev One field of the struct. Its encoding starts with a word for the place of the struct.
    function _word(MarketTerms memory t, uint256 field) private pure returns (uint256 word) {
        bytes memory code = abi.encode(t);
        uint256 at = 32 * (field + 2);
        assembly {
            word := mload(add(code, at))
        }
    }

    function _with(string memory key, uint256 value) private returns (string memory) {
        return _replaced(key, vm.toString(value));
    }

    /// @dev The file with another value, as text.
    function _replaced(string memory key, string memory value) private returns (string memory) {
        string memory copy = vm.serializeJson(string.concat("copy", key, value), json);
        string memory name = vm.replace(key, ".", "");
        copy = vm.serializeString(string.concat("copy", key, value), name, value);
        return copy;
    }

    function test_numberThatIsNone() public {
        string memory text = _replaced(".seedDeposit", "twenty");
        vm.expectRevert();
        reader.parse(text);
        text = _replaced(".seedDeposit", "-1");
        vm.expectRevert();
        reader.parse(text);
    }

    function test_missingValue() public {
        string[21] memory names = _numbers();
        for (uint256 i; i < names.length; ++i) {
            _refusesWithout(names[i]);
        }
        _refusesWithout("label");
        _refusesWithout("asset");
        _refusesWithout("priceFeed");
        _refusesWithout("pool");
        vm.expectRevert();
        reader.read("test/fixtures/NONE.json");
    }

    function _refusesWithout(string memory name) private {
        string memory quoted = string.concat("\"", name, "\"");
        string memory without = vm.replace(json, quoted, "\"other\"");
        assertNotEq(without, json, name);
        vm.expectRevert();
        reader.parse(without);
    }
}
