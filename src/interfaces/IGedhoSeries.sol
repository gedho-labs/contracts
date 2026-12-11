// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Series, Status} from "../types/GedhoTypes.sol";
import {IGedhoUpgradeable} from "./IGedhoControl.sol";

/// @notice Splits FV into Fix and Yield, joins them again and settles the series. One series at a
/// time. It has no Admin functions.
interface IGedhoSeries is IGedhoUpgradeable {
    /// @notice Marks the proxy as initialized, once. The series contract has nothing else to set.
    /// @custom:caller deployer
    function initialize() external;

    event SeriesOpened(
        uint256 indexed seriesId,
        address indexed fix,
        address indexed yield,
        uint64 maturity,
        uint256 sharePrice,
        int256 fundingIndex,
        uint256 sharesPerPack,
        uint256 feeRate
    );
    event Split(
        uint256 indexed seriesId,
        address indexed from,
        address indexed to,
        uint256 packs,
        uint256 sharesLocked
    );
    event Merged(
        uint256 indexed seriesId,
        address indexed from,
        address indexed to,
        uint256 packs,
        uint256 sharesReturned
    );
    event SeriesSettled(
        uint256 indexed seriesId,
        uint256 sharePrice,
        int256 fundingIndex,
        uint256 packs,
        uint256 packValue,
        uint256 yieldValue,
        uint256 yieldUsdg,
        uint256 sharesBurned,
        uint256 fixShares
    );
    event SeriesFunded(uint256 indexed seriesId, uint256 usdg, uint256 totalFunded);
    event YieldRedeemed(
        uint256 indexed seriesId,
        address indexed owner,
        address indexed to,
        uint256 amount,
        uint256 usdg
    );
    event FixRedeemed(
        uint256 indexed seriesId,
        address indexed owner,
        address indexed to,
        uint256 amount,
        uint256 shares
    );
    /// @notice `yieldLimit` is what Yield gets first from one pack, USD with 18 decimals.
    event SeriesWoundDown(uint256 indexed seriesId, uint256 packs, uint256 yieldLimit);
    event WindDownRedeemed(
        uint256 indexed seriesId,
        address indexed owner,
        uint256 fix,
        uint256 yield,
        uint256 usdg,
        uint256 asset
    );

    /// @notice There is no open series.
    error NoSeries();
    /// @notice The last series is not settled and fully paid.
    error SeriesActive();
    /// @notice The position was not reset for a new series.
    error ResetMissing();
    /// @notice One share is worth nothing, so there is no size for a pack.
    error SharesWorthless();
    /// @notice The series is past its end, so it cannot be split.
    error SeriesMatured();
    /// @notice The series has not ended.
    error SeriesNotMatured(uint64 maturity);
    /// @notice The series is already settled.
    error AlreadySettled();
    /// @notice The series is not settled.
    error NotSettled();
    /// @notice The USDG for Yield has not all arrived.
    error YieldNotFunded(uint256 missing);
    /// @notice The status does not allow this.
    error StatusForbids(Status status);
    /// @notice The last hourly report is not of the current hour.
    error ReportNotFresh(uint64 lastHour);
    /// @notice A command or a round is open.
    error PositionMoving();
    /// @notice Lighter stopped for good.
    error LighterStopped();
    /// @notice Nothing was asked.
    error ZeroAmount();
    /// @notice A series cannot have this length on this chain.
    error BadSeriesLength(uint256 length);
    /// @notice Only the vault can call this.
    error NotVault();

    /// @notice Opens the next series at the price of one share now. Anyone can call it.
    /// @custom:caller anyone
    function openSeries() external returns (uint256 seriesId);

    /// @notice Locks FV and mints the same number of Fix and Yield.
    /// @dev Reads no report and no price. Not stopped by a hold or by Admin, only by a pause.
    /// @custom:caller anyone
    function split(uint256 packs, address to) external returns (uint256 sharesLocked);

    /// @notice Burns Fix and Yield and returns FV.
    /// @dev Reads no report and no price. Only a pause stops it before settlement. In a wind-down it
    /// works for pairs that were not redeemed.
    /// @custom:caller anyone
    function merge(uint256 packs, address to) external returns (uint256 sharesReturned);

    /// @notice Settles the series at the first valid report at or after its end. Anyone can call it,
    /// except during a pause: then only the guardian or Admin.
    /// @custom:caller anyone
    function settle() external;

    /// @notice Pays USDG for Yield of a settled series. No time limit.
    /// @custom:caller anyone
    function redeemYield(uint256 seriesId, uint256 amount, address to)
        external
        returns (uint256 usdg);

    /// @notice Pays FV for Fix of a settled series. No time limit.
    /// @custom:caller anyone
    function redeemFix(uint256 seriesId, uint256 amount, address to)
        external
        returns (uint256 shares);

    /// @notice Counts USDG that arrived for a settled series.
    /// @dev Vault only.
    /// @custom:caller vault
    function fundSeries(uint256 seriesId, uint256 usdg) external;

    /// @notice Fixes the claim of Yield when the vault winds down.
    /// @dev Vault only.
    /// @custom:caller vault
    function beginWindDown() external;

    /// @notice Burns Fix and Yield of a series that was open at the wind-down. Pays Yield first
    /// within the money of the packs, and Fix from the rest. Later arrivals are paid by calling it
    /// again with zero.
    /// @custom:caller anyone
    function windDownRedeem(uint256 fix, uint256 yield)
        external
        returns (uint256 usdg, uint256 asset);

    /// @notice Seconds from the last reported hour to the end of a series that opens now. It never
    /// changes.
    /// @custom:caller view
    function seriesLength() external view returns (uint64);

    /// @custom:caller view
    function currentSeries() external view returns (uint256 seriesId);

    /// @notice Whether Fix and Yield may move from `from` to `to` now. Fix and Yield ask it on every
    /// transfer, so its name and form never change. False during a pause, unless one side is zero, the
    /// vault, the queue or this contract.
    /// @custom:caller view
    function transferAllowed(address from, address to) external view returns (bool);

    /// @custom:caller view
    function seriesInfo(uint256 seriesId) external view returns (Series memory);

    /// @notice Value of one pack, one Fix and one Yield now, USD with 18 decimals.
    /// @dev fixValue + yieldValue = packValue. After the settlement Yield is worth its USDG, Fix is worth
    /// its FV at the price now, and the pack is worth both.
    /// @custom:caller view
    function packValues(uint256 seriesId)
        external
        view
        returns (uint256 packValue, uint256 fixValue, uint256 yieldValue);

    /// @custom:caller view
    function previewSplit(uint256 packs) external view returns (uint256 sharesLocked);

    /// @custom:caller view
    function previewMerge(uint256 packs) external view returns (uint256 sharesReturned);
}
