// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {LighterCommands} from "../../src/libraries/LighterCommands.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";

/// @notice The same commands as LighterCodec. The target can be any contract, so tests can point it at a
/// mock.
contract MockCodec is ILighterCodec {
    IGedhoMarket public immutable override market;
    address public target;

    constructor(IGedhoMarket market_, address target_) {
        market = market_;
        target = target_;
    }

    function initialize() external override {}

    function setTarget(address target_) external {
        target = target_;
    }

    function closeShort(uint48 accountIndex, uint256 size, uint256 maxPrice)
        external
        view
        returns (bytes memory)
    {
        MarketTerms memory t = market.terms();
        return LighterCommands.closeShort(
            accountIndex, t.lighterMarket, market.shortLot(), t.lighterPriceDecimals, size, maxPrice
        );
    }

    function cancelAllOrders(uint48 accountIndex) external pure returns (bytes memory) {
        return LighterCommands.cancelAllOrders(accountIndex);
    }

    function withdraw(uint48 accountIndex, uint256 amount) external pure returns (bytes memory) {
        return LighterCommands.withdraw(accountIndex, amount);
    }

    function setApiKey(uint48 accountIndex, uint8 slot, bytes calldata publicKey)
        external
        pure
        returns (bytes memory)
    {
        return LighterCommands.setApiKey(accountIndex, slot, publicKey);
    }

    function removeApiKey(uint48 accountIndex, uint8 slot) external pure returns (bytes memory) {
        return LighterCommands.removeApiKey(accountIndex, slot);
    }
}
