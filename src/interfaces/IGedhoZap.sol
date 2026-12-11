// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice Joins several user steps into one transaction. It has no permission in the other
/// contracts and keeps nothing after a call: what is left goes back to the caller.
/// @dev Prices are USDG (6 decimals) for 1e18 of the token. A price limit stops a trade in a pool at
/// that price before its fee; the part the pool does not take waits for a round in GedhoQueue, in the
/// name of the caller, or comes back when the queue refuses it. A least amount of the instant part, zero
/// for none, fails the whole call when the pool gives less (ReceivedTooLittle).
interface IGedhoZap {
    /// @notice ERC-2612 approval, so that a separate approve is not needed. Ignored when deadline is
    /// zero.
    struct Permit {
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    event IncomeLocked(
        address indexed owner, uint256 indexed seriesId, uint256 packs, uint256 usdg
    );
    event YieldBoughtBack(
        address indexed owner, uint256 indexed seriesId, uint256 packs, uint256 cost
    );
    /// @notice `usdgQueued` waits for a round as request `requestId`, zero when nothing does.
    event SharesBought(
        address indexed owner,
        uint256 usdgSpent,
        uint256 shares,
        uint256 usdgQueued,
        uint256 requestId
    );
    /// @notice `sharesQueued` waits for a round as request `requestId`, zero when nothing does.
    event SharesSold(
        address indexed owner,
        uint256 sharesSold,
        uint256 usdg,
        uint256 sharesQueued,
        uint256 requestId
    );
    event PoolCreated(uint256 indexed seriesId, address indexed pool);
    event SharePoolCreated(address indexed pool);

    /// @notice The deadline of the caller passed.
    error Expired();
    /// @notice The sale gave less than the caller accepts.
    error ReceivedTooLittle(uint256 received, uint256 minimum);
    /// @notice The series has no pool.
    error NoPool(uint256 seriesId);
    /// @notice The series does not exist.
    error UnknownSeries(uint256 seriesId);
    /// @notice Fix and USDG need a least price for the Yield.
    error NoLeastPrice();
    /// @notice The series no longer splits.
    error SeriesEnded(uint256 seriesId);
    /// @notice One share is worth nothing, so the FV pool has no start price.
    error NoSharePrice();
    /// @notice The owner of the request chose more than FV; fulfillEntry of GedhoQueue carries it out.
    error ChoiceNotShares(uint256 requestId);
    /// @notice The pool was already created through this contract.
    error PoolExists(address pool);
    /// @notice The request does not belong to the caller.
    error NotRequestOwner(uint256 requestId);
    /// @notice The router does not swap in the pools of the factory.
    error WrongRouter();
    /// @notice Only a pool that this contract moves to its start price calls back, and it is owed
    /// nothing.
    error NotOwed();
    /// @notice Too little gas for a step that may fail. Call again with more.
    error GasTooLow();

    // ---------------------------------------------------------------- instant

    /// @notice USDG to FV. Buys at least `minShares` FV in the pool up to `maxPrice`. The rest of the
    /// USDG asks to enter when it is at least the smallest deposit, and comes back otherwise.
    /// @custom:caller anyone
    function buyShares(
        uint256 usdg,
        uint256 maxPrice,
        uint256 minShares,
        uint256 deadline,
        Permit calldata usdgPermit
    ) external returns (uint256 shares, uint256 requestId);

    /// @notice USDG to Fix and USDG. Buys FV like buyShares, splits at least `minPacks` of it in the
    /// current series, and sells the Yield down to `minYieldPrice` after the fee of its pool; Yield that
    /// does not sell comes back. The rest of the USDG asks to enter with the same choice. FV below one
    /// pack comes back.
    /// @custom:caller anyone
    function buyFixAndUsdg(
        uint256 usdg,
        uint256 maxPrice,
        uint256 minPacks,
        uint256 minYieldPrice,
        uint256 deadline,
        Permit calldata usdgPermit
    ) external returns (uint256 packs, uint256 usdgOut, uint256 requestId);

    /// @notice FV to USDG. Sells FV in the pool down to `minPrice`, for at least `minUsdg`. The rest
    /// asks to leave.
    /// @custom:caller anyone
    function sellShares(
        uint256 shares,
        uint256 minPrice,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata sharePermit
    ) external returns (uint256 usdg, uint256 requestId);

    /// @notice Fix to USDG. Buys `packs` Yield of the current series for at most `maxUsdg` of the
    /// caller, joins them with Fix, and sells the FV like sellShares.
    /// @custom:caller anyone
    function sellFix(
        uint256 packs,
        uint256 maxUsdg,
        uint256 minPrice,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata fixPermit,
        Permit calldata usdgPermit
    ) external returns (uint256 cost, uint256 usdg, uint256 requestId);

    // ---------------------------------------------------------------- series

    /// @notice Claims an entry, splits `packs` from the FV of the caller, and sells the Yield for at
    /// least `minUsdg`. Fix and USDG go to the caller, and Yield that did not sell when `minUsdg`
    /// allows it.
    /// @dev `requestId` is zero when the entry was already claimed. Otherwise the request must
    /// belong to the caller.
    /// @custom:caller anyone
    function lockIncome(
        uint256 requestId,
        uint256 packs,
        uint256 minUsdg,
        uint256 deadline,
        Permit calldata sharePermit
    ) external returns (uint256 usdg);

    /// @notice Buys `packs` Yield of the current series for at most `maxUsdg` of the caller, joins them
    /// with Fix of the caller, and asks to leave with the FV. The request belongs to the caller.
    /// @custom:caller anyone
    function buyBackAndExit(
        uint256 packs,
        uint256 maxUsdg,
        uint256 deadline,
        Permit calldata fixPermit,
        Permit calldata usdgPermit
    ) external returns (uint256 cost, uint256 requestId);

    // ---------------------------------------------------------------- pools

    /// @notice Creates the Yield pool of a series at its start price. Takes an existing pool as it is
    /// when it has liquidity, and moves it to the start price when it has none. Anyone can call it,
    /// once for each series.
    /// @custom:caller anyone
    function createPool(uint256 seriesId) external returns (address pool);

    /// @notice Creates the FV pool of the market at the price of one share now, in the same way.
    /// Anyone can call it, once.
    /// @custom:caller anyone
    function createSharePool() external returns (address pool);

    /// @custom:caller view
    function poolOf(uint256 seriesId) external view returns (address);

    /// @custom:caller view
    function sharePool() external view returns (address);

    /// @custom:caller view
    function vault() external view returns (address);
}
