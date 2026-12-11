// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";

/// @notice Lighter commands in the form of the contract on Robinhood Chain. A command that moves money
/// to a chosen receiver is not here: the vault builds those itself.
library LighterCommands {
    /// @dev A key limb must be below this. The zero key is refused.
    uint64 internal constant KEY_MODULUS = 0xffffffff00000001;
    /// @dev Lighter refuses a withdrawal of this size or more.
    uint64 internal constant MAX_WITHDRAWAL = 2 ** 60;

    /// @dev Five little-endian numbers of 63 bits. Nobody knows the private key, and Lighter accepts it.
    function ownerlessKey() internal pure returns (bytes memory key) {
        key = new bytes(40);
        for (uint256 i; i < 5; ++i) {
            uint64 limb = uint64(uint256(keccak256(abi.encode("gedho.lighter.no-owner", i))) >> 193);
            for (uint256 j; j < 8; ++j) {
                key[i * 8 + j] = bytes1(uint8(limb >> (8 * j)));
            }
        }
    }

    /// @dev Buying, reduce-only. A size of zero closes the whole short. The price is rounded up to the
    /// price step of the market.
    function closeShort(
        uint48 accountIndex,
        uint16 marketId,
        uint256 lot,
        uint8 priceDecimals,
        uint256 size,
        uint256 maxPrice
    ) internal pure returns (bytes memory) {
        if (lot == 0 || size % lot != 0 || priceDecimals > 8) {
            revert ILighterCodec.ValueOutOfRange();
        }
        uint256 lots = size / lot;
        if (lots > type(uint48).max) revert ILighterCodec.ValueOutOfRange();
        uint256 step = 10 ** (8 - priceDecimals);
        if (maxPrice > type(uint256).max - (step - 1)) revert ILighterCodec.ValueOutOfRange();
        uint256 price = (maxPrice + step - 1) / step;
        if (price == 0 || price > type(uint32).max) revert ILighterCodec.ValueOutOfRange();
        return abi.encodeCall(
            IZkLighter.createOrder, (accountIndex, marketId, uint48(lots), uint32(price), 0, 1)
        );
    }

    function cancelAllOrders(uint48 accountIndex) internal pure returns (bytes memory) {
        return abi.encodeCall(IZkLighter.cancelAllOrders, (accountIndex));
    }

    function withdraw(uint48 accountIndex, uint256 amount) internal pure returns (bytes memory) {
        if (amount == 0 || amount >= MAX_WITHDRAWAL) revert ILighterCodec.ValueOutOfRange();
        return abi.encodeCall(
            IZkLighter.withdraw,
            (accountIndex, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, uint64(amount))
        );
    }

    function setApiKey(uint48 accountIndex, uint8 slot, bytes calldata publicKey)
        internal
        pure
        returns (bytes memory)
    {
        if (slot > P.MAX_API_KEY_SLOT) revert ILighterCodec.ValueOutOfRange();
        _checkKey(publicKey);
        return abi.encodeCall(IZkLighter.changePubKey, (accountIndex, slot, publicKey));
    }

    function removeApiKey(uint48 accountIndex, uint8 slot) internal pure returns (bytes memory) {
        if (slot > P.MAX_API_KEY_SLOT) revert ILighterCodec.ValueOutOfRange();
        return abi.encodeCall(IZkLighter.changePubKey, (accountIndex, slot, ownerlessKey()));
    }

    /// @dev Forty bytes, five little-endian limbs below the modulus, not all zero.
    function _checkKey(bytes calldata key) private pure {
        if (key.length != 40) revert ILighterCodec.ValueOutOfRange();
        bool zero = true;
        for (uint256 i; i < 40; i += 8) {
            uint64 limb;
            for (uint256 j; j < 8; ++j) {
                limb |= uint64(uint8(key[i + j])) << uint64(8 * j);
            }
            if (limb >= KEY_MODULUS) revert ILighterCodec.ValueOutOfRange();
            if (limb != 0) zero = false;
        }
        if (zero) revert ILighterCodec.ValueOutOfRange();
    }
}
