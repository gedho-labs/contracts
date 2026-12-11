// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {stdJson} from "forge-std/StdJson.sol";
import {Vm} from "forge-std/Vm.sol";

import {MarketTerms} from "../src/types/MarketTerms.sol";

/// @notice Reads the terms of a market from its file. Every value is read by its name, so the order in
/// the file does not matter, and a value that does not fit its type fails.
library MarketFile {
    using stdJson for string;

    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function read(string memory path) internal view returns (MarketTerms memory) {
        return parse(VM.readFile(path));
    }

    function parse(string memory json) internal pure returns (MarketTerms memory t) {
        t.label = json.readString(".label");
        t.asset = json.readAddress(".asset");
        t.priceFeed = json.readAddress(".priceFeed");
        t.pool = json.readAddress(".pool");
        t.lighterMarket = uint16(_number(json, ".lighterMarket", 16));
        t.lighterSizeDecimals = uint8(_number(json, ".lighterSizeDecimals", 8));
        t.lighterPriceDecimals = uint8(_number(json, ".lighterPriceDecimals", 8));
        t.maintenanceMarginBps = uint16(_number(json, ".maintenanceMarginBps", 16));
        t.fundingLimitHour = uint64(_number(json, ".fundingLimitHour", 64));
        t.fundingLimitDay = uint64(_number(json, ".fundingLimitDay", 64));
        t.fundingLimitMonth = uint64(_number(json, ".fundingLimitMonth", 64));
        t.positionTolerance = uint128(_number(json, ".positionTolerance", 128));
        t.fillPriceToleranceBps = uint16(_number(json, ".fillPriceToleranceBps", 16));
        t.liquidationMarginBps = uint16(_number(json, ".liquidationMarginBps", 16));
        t.maxPriceAge = uint32(_number(json, ".maxPriceAge", 32));
        t.twapToleranceBps = uint16(_number(json, ".twapToleranceBps", 16));
        t.swapToleranceBps = uint16(_number(json, ".swapToleranceBps", 16));
        t.contractOrderToleranceBps = uint16(_number(json, ".contractOrderToleranceBps", 16));
        t.adjustRiseBps = uint16(_number(json, ".adjustRiseBps", 16));
        t.guardRiseBps = uint16(_number(json, ".guardRiseBps", 16));
        t.emergencyRiseBps = uint16(_number(json, ".emergencyRiseBps", 16));
        t.seedDeposit = uint64(_number(json, ".seedDeposit", 64));
        t.seedCollateral = uint64(_number(json, ".seedCollateral", 64));
        t.minDeposit = uint64(_number(json, ".minDeposit", 64));
        t.yieldPoolStartPrice = uint64(_number(json, ".yieldPoolStartPrice", 64));
    }

    function _number(string memory json, string memory key, uint256 bits)
        private
        pure
        returns (uint256 value)
    {
        value = json.readUint(key);
        require(value >> bits == 0, string.concat("too large: ", key));
    }
}
