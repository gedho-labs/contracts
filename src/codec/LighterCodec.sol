// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoAccess} from "../control/GedhoAccess.sol";
import {MarketUpgradeable} from "../control/MarketUpgradeable.sol";
import {IGedhoControl} from "../interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {LighterCommands} from "../libraries/LighterCommands.sol";
import {MarketTerms} from "../types/MarketTerms.sol";

/// @notice Builds Lighter commands that move no money to a chosen receiver. It holds nothing and has no
/// permission. The vault replaces it through the 72 hour timelock; the target of the commands is part of
/// the code, so a new target is a new codec.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
contract LighterCodec is MarketUpgradeable, ILighterCodec {
    IGedhoMarket public immutable override market;
    address public immutable override target;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IGedhoMarket market_, address target_, IGedhoControl control) GedhoAccess(control) {
        market = market_;
        target = target_;
    }

    function initialize() external override initializer {}

    // ---------------------------------------------------------------- upgrade

    function version() public pure virtual override returns (uint256) {
        return 1;
    }

    function fingerprint() public view virtual override returns (bytes32) {
        return keccak256(abi.encode(CONTROL, market, target));
    }

    // ---------------------------------------------------------------- commands

    function closeShort(uint48 accountIndex, uint256 size, uint256 maxPrice)
        external
        view
        override
        returns (bytes memory)
    {
        MarketTerms memory t = market.terms();
        return LighterCommands.closeShort(
            accountIndex, t.lighterMarket, market.shortLot(), t.lighterPriceDecimals, size, maxPrice
        );
    }

    function cancelAllOrders(uint48 accountIndex) external pure override returns (bytes memory) {
        return LighterCommands.cancelAllOrders(accountIndex);
    }

    function withdraw(uint48 accountIndex, uint256 amount)
        external
        pure
        override
        returns (bytes memory)
    {
        return LighterCommands.withdraw(accountIndex, amount);
    }

    function setApiKey(uint48 accountIndex, uint8 slot, bytes calldata publicKey)
        external
        pure
        override
        returns (bytes memory)
    {
        return LighterCommands.setApiKey(accountIndex, slot, publicKey);
    }

    function removeApiKey(uint48 accountIndex, uint8 slot)
        external
        pure
        override
        returns (bytes memory)
    {
        return LighterCommands.removeApiKey(accountIndex, slot);
    }
}
