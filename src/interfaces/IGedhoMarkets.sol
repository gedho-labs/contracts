// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice On-chain list of markets. It holds no money and has no power over a vault. Indexers and
/// apps find each set of contracts here, and the FV/USDG pool through its zap.
interface IGedhoMarkets {
    /// @notice One market: the contracts that belong together. The list records the vault, not the
    /// other two contracts of its code.
    struct Set {
        address market;
        address vault;
        address queue;
        address series;
        address oracle;
        address codec;
        address zap;
    }

    /// @notice A market was added. `id` starts at 1.
    event MarketAdded(uint256 indexed id, string label, address indexed vault, address zap);
    /// @notice A market was marked closed. Exit, redeem and claim still run.
    event MarketClosed(uint256 indexed id, string label, address indexed vault);

    /// @notice The caller is not Admin.
    error NotAdmin();
    /// @notice An address of the set is missing, or the vault is not of this market and codec, or its
    /// queue, series, oracle or zap is another.
    error BadSet();
    /// @notice An active market already uses this label.
    error LabelTaken(string label);
    /// @notice This vault is already on the list.
    error AlreadyListed(address vault);
    /// @notice No market has this id.
    error UnknownMarket(uint256 id);
    /// @notice This market is already marked closed.
    error AlreadyClosed(uint256 id);

    /// @notice Adds a market. Admin only. Two active markets may not share a label.
    /// @custom:caller admin
    function add(Set calldata set) external returns (uint256 id);

    /// @notice Hides the market from the active list. Exit, redeem and claim still run. Admin only.
    /// @custom:caller admin
    function close(uint256 id) external;

    /// @notice Every market, including closed ones.
    /// @custom:caller view
    function count() external view returns (uint256);

    /// @custom:caller view
    function get(uint256 id) external view returns (Set memory set, bool closed);

    /// @custom:caller view
    function labelOf(uint256 id) external view returns (string memory);

    /// @notice Active market with this label, or zero.
    /// @custom:caller view
    function idOf(string calldata label) external view returns (uint256);

    /// @custom:caller view
    function idOfVault(address vault) external view returns (uint256);

    /// @notice Markets that are not marked closed.
    /// @custom:caller view
    function activeCount() external view returns (uint256);

    /// @notice `i` from 0 to `activeCount() - 1`.
    /// @custom:caller view
    function activeAt(uint256 i) external view returns (uint256 id);

    /// @notice FV/USDG pool of the market, or zero before it is created.
    /// @custom:caller view
    function sharePool(uint256 id) external view returns (address);
}
