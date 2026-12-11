// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice The part of the Lighter contract interface that Gedho uses.
/// @dev Every command is queued on chain and executed by Lighter later. A successful transaction
/// does not mean that Lighter executed the command.
interface IZkLighter {
    event NewPriorityRequest(
        address sender,
        uint64 serialId,
        uint8 pubdataType,
        bytes pubData,
        uint64 expirationTimestamp
    );
    event Deposit(
        uint48 toAccountIndex,
        address toAddress,
        uint16 assetIndex,
        uint8 routeType,
        uint128 baseAmount
    );
    event WithdrawPending(address indexed owner, uint16 assetIndex, uint128 baseAmount);
    event DesertMode();

    /// @notice Adds collateral. The first deposit gives `to` an account index.
    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount)
        external
        payable;

    /// @notice Replaces one API key. `pubKey` is 40 bytes. The zero key is refused.
    function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey) external;

    /// @notice Sends an order. Lighter treats it as reduce-only and immediate-or-cancel.
    /// @param baseAmount Size with the size decimals of the market (4 for ETH, 5 for BTC). Zero means the whole position.
    /// @param price Worst price with the price decimals of the market (2 for ETH, 1 for BTC).
    /// @param isAsk 1 sells, 0 buys.
    /// @param orderType 0 is a limit order, 1 is a market order.
    function createOrder(
        uint48 accountIndex,
        uint16 marketIndex,
        uint48 baseAmount,
        uint32 price,
        uint8 isAsk,
        uint8 orderType
    ) external;

    function cancelAllOrders(uint48 accountIndex) external;

    /// @notice Asks for a withdrawal to the owner of the account, which is always the caller.
    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount)
        external;

    /// @notice Pays a finished withdrawal to `owner`. Anyone can call it.
    function withdrawPendingBalance(address owner, uint16 assetIndex, uint128 baseAmount) external;

    /// @notice Stops Lighter for good when the oldest command is past its deadline. Anyone can call
    /// it. Returns false when the deadline has not passed.
    function activateDesertMode() external returns (bool);

    /// @notice Credits the final value of an account after Lighter stopped. Anyone can call it with
    /// a valid proof. The money can only go to the owner of the account.
    function performDesert(
        uint48 accountIndex,
        address l1Address,
        uint16 assetIndex,
        uint128 totalBaseAmount,
        bytes calldata proof
    ) external;

    /// @notice Credits deposits that Lighter never processed before it stopped. Anyone can call it.
    function cancelOutstandingDepositsForDesertMode(uint64 n, bytes[] calldata priorityPubData)
        external;

    function desertMode() external view returns (bool);

    /// @notice Seconds that Lighter has to process a command.
    function PRIORITY_EXPIRATION() external view returns (uint256);

    function openPriorityRequestCount() external view returns (uint64);

    function getPendingBalance(address owner, uint16 assetIndex) external view returns (uint128);

    /// @notice Account index of `owner`, 0 when it has no account.
    function addressToAccountIndex(address owner) external view returns (uint48);
}
