// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoMarket} from "./IGedhoMarket.sol";

/// @notice Builds Lighter commands that move no money to a chosen receiver. It holds nothing and
/// has no permission. Deposits and the collection of finished withdrawals are not here: the vault
/// builds them itself with its own address as the receiver. It runs behind a UUPS proxy.
interface ILighterCodec {
    /// @notice The size, price or key does not fit the Lighter format.
    error ValueOutOfRange();

    /// @notice Once, through the proxy, in the transaction that deploys it.
    /// @custom:caller deployer
    function initialize() external;

    /// @notice Market whose orders it builds.
    /// @custom:caller view
    function market() external view returns (IGedhoMarket);

    /// @notice Contract that receives the commands.
    /// @custom:caller view
    function target() external view returns (address);

    /// @notice Market order that can only reduce the short. Lighter refuses it when size times price is
    /// above the quote limit of the market.
    /// @param size In the decimals of the asset, a multiple of the lot. Zero means the whole short.
    /// @param maxPrice Worst price with 8 decimals, rounded up to the Lighter price step.
    /// @custom:caller view
    function closeShort(uint48 accountIndex, uint256 size, uint256 maxPrice)
        external
        view
        returns (bytes memory);

    /// @custom:caller view
    function cancelAllOrders(uint48 accountIndex) external view returns (bytes memory);

    /// @notice Withdrawal to the owner of the account, which is the vault.
    /// @param amount USDG with 6 decimals.
    /// @custom:caller view
    function withdraw(uint48 accountIndex, uint256 amount) external view returns (bytes memory);

    /// @notice Installs an API key.
    /// @custom:caller view
    function setApiKey(uint48 accountIndex, uint8 slot, bytes calldata publicKey)
        external
        view
        returns (bytes memory);

    /// @notice Replaces an API key by a key that nobody owns.
    /// @custom:caller view
    function removeApiKey(uint48 accountIndex, uint8 slot) external view returns (bytes memory);
}
