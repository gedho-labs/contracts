// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @title Gedho parameters
/// @notice The same for every market and fixed for this version. What differs between markets is in
/// MarketTerms. Percentages are in basis points (1 bp = 0.01%), except funding limits, which are scaled
/// by 1e18.
library GedhoParameters {
    // Units
    uint256 internal constant SHARE_UNIT = 1e18;
    /// @dev USD per share (18) = USDG (6) * SHARE_PRICE_SCALE / shares (18).
    uint256 internal constant SHARE_PRICE_SCALE = 1e30;

    // Lighter
    uint16 internal constant LIGHTER_ASSET_USDG = 3;
    uint8 internal constant LIGHTER_ROUTE_PERPS = 0;
    /// @dev Lighter refuses a deposit below this.
    uint256 internal constant LIGHTER_MIN_DEPOSIT = 1e6;
    /// @dev API key slots 0 to 3 belong to the Lighter web and mobile apps.
    uint8 internal constant MIN_API_KEY_SLOT = 4;
    uint8 internal constant MAX_API_KEY_SLOT = 254;

    // Rounds
    uint256 internal constant ROUND_LENGTH = 1 hours;
    uint256 internal constant ROUND_CLOSE_START = 5 minutes;
    uint256 internal constant ROUND_CLOSE_END = 20 minutes;
    /// @dev Orders of a round count until this moment after the hour.
    uint256 internal constant ROUND_ORDER_DEADLINE = 25 minutes;
    /// @dev Life of an operator order outside a round, never past the next hour.
    uint256 internal constant COMMAND_LIFETIME = 20 minutes;
    /// @dev No operator command starts this close to the next hour.
    uint256 internal constant MIN_COMMAND_TIME = 5 minutes;
    /// @dev An entry without all of its asset is final this long after its deadline.
    uint256 internal constant ENTRY_ASSET_PATIENCE = 1 hours;

    // Reports
    uint256 internal constant REPORT_LATE_AFTER = 70 minutes;
    uint256 internal constant OPERATOR_SILENT_AFTER = 2 hours;
    uint256 internal constant WIND_DOWN_AFTER = 14 days;
    uint256 internal constant EXCEPTIONAL_REPORT_DELAY = 24 hours;
    uint256 internal constant REPORT_TOLERANCE_USDG = 0.01e6;
    uint256 internal constant FUNDING_WINDOW_DAY = 24;
    uint256 internal constant FUNDING_WINDOW_MONTH = 720;
    uint256 internal constant FUNDING_RING = 721;
    /// @dev Longest time for which Admin can lift the day and month limits.
    uint256 internal constant MAX_FUNDING_ALLOWANCE = 7 days;
    uint256 internal constant POSITION_TOLERANCE_BPS = 20;
    uint256 internal constant CASH_TOLERANCE_BPS = 50;
    uint256 internal constant CASH_TOLERANCE_MIN = 1e6;
    /// @dev A cent of rounding is far more than 1% of the smallest fill.
    uint256 internal constant FILL_NOTIONAL_SLACK = 0.02e6;

    // Prices
    uint32 internal constant TWAP_WINDOW = 10 minutes;

    // Position
    /// @dev Equity of the short over its value, at 2x.
    uint256 internal constant TARGET_MARGIN_BPS = 5000;
    /// @dev How long ago an adjustment must already have been due for guard() without silence.
    uint256 internal constant GUARD_SUSTAINED = 30 minutes;
    uint256 internal constant REOPEN_WINDOW = 30 minutes;
    /// @dev Time for an operator to repair a difference between the asset and the short.
    uint256 internal constant REPAIR_WINDOW = 30 minutes;
    /// @dev Worst price as a multiple of the last Chainlink price, when that price is old.
    uint256 internal constant OLD_PRICE_MULTIPLE = 2;

    // Money on its way
    uint256 internal constant MIN_SWEEP = 1e6;
    /// @dev Tickets that one collect() fills. The next call goes on.
    uint256 internal constant MAX_TICKETS_FILLED = 50;
    /// @dev Requests since this long before the last report are counted as already asked again.
    uint256 internal constant RETRY_AFTER = 1 hours;
    /// @dev What is missing up to this is asked again at once; above it, half in one call.
    uint256 internal constant RETRY_WHOLE = 1e6;

    // Limits for the terms of a market
    uint256 internal constant MAX_LABEL_LENGTH = 8;
    uint256 internal constant MIN_ASSET_DECIMALS = 8;
    uint256 internal constant MAX_ASSET_DECIMALS = 18;
    /// @dev Without the limits of a day and a month, 192 hours at this rate are 5% of the short.
    uint256 internal constant MAX_FUNDING_LIMIT_HOUR = 0.00026e18;
    /// @dev Above the maintenance margin. Two reporters could invent a liquidation below it.
    uint256 internal constant MAX_LIQUIDATION_MARGIN_GAP_BPS = 380;
    uint256 internal constant MAX_TOLERANCE_BPS = 2000;
    uint256 internal constant MAX_PRICE_AGE = 2 days;
    /// @dev A difference of less than a lot cannot be repaired.
    uint256 internal constant MIN_POSITION_TOLERANCE_LOTS = 10;
    /// @dev Of the short of the smallest deposit.
    uint256 internal constant MIN_DEPOSIT_LOTS = 50;
    /// @dev Lighter keeps prices in whole steps. Fewer steps make them too rough.
    uint256 internal constant MIN_PRICE_STEPS = 1000;
    /// @dev The worst price of an order fits Lighter up to this multiple of the price at the start.
    uint256 internal constant PRICE_HEADROOM = 100;

    // Wind-down
    uint256 internal constant WIND_DOWN_ASSET_AFTER = 30 days;

    // Shares
    /// @dev Owner of the shares of the first deposit. They stay there.
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // Series and pool
    uint256 internal constant SERIES_LENGTH = 30 days;
    /// @dev Outside mainnet a series may be shorter, but two of them never end on the same day.
    uint256 internal constant MIN_SERIES_LENGTH = 1 days;
    /// @dev Largest difference between the asset price and the price at 2x when a series opens.
    uint256 internal constant SERIES_OPEN_TOLERANCE_BPS = 500;
    uint24 internal constant YIELD_POOL_FEE = 10_000;
    uint24 internal constant SHARE_POOL_FEE = 500;
    /// @dev Gas for a trade that may fail when anyone may call for another. It always gets this much,
    /// so the caller cannot make it fail.
    uint256 internal constant TRY_GAS = 1_000_000;

    // Roles
    /// @dev A pause ends by itself after this.
    uint256 internal constant PAUSE_LENGTH = 14 days;
    /// @dev Highest protocol fee, 1e18 is 100%.
    uint256 internal constant MAX_FEE = 0.2e18;
}
