// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {RobinhoodChain} from "../config/RobinhoodChain.sol";
import {GedhoAccess} from "../control/GedhoAccess.sol";
import {GedhoUpgradeable} from "../control/GedhoUpgradeable.sol";
import {MarketUpgradeable} from "../control/MarketUpgradeable.sol";
import {IGedhoControl, IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {Series} from "../types/GedhoTypes.sol";
import {SeriesState} from "../types/SeriesState.sol";

/// @notice The addresses, the length and the storage of the series. It runs behind a UUPS proxy, and
/// everything it stores is in the slot of ERC-7201. Fix and Yield tokens are not upgradeable; they point at
/// the proxy.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
abstract contract SeriesBase is ReentrancyGuardTransient, MarketUpgradeable, IGedhoSeries {
    IGedhoVault internal immutable VAULT;
    IGedhoQueue internal immutable QUEUE;
    IReportOracle internal immutable ORACLE;
    IZkLighter internal immutable LIGHTER;
    IERC20 internal immutable USDG;
    uint64 private immutable LENGTH;

    /// @custom:storage-location erc7201:gedho.storage.Series
    struct SeriesStorage {
        SeriesState state;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("gedho.storage.Series")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant SERIES_STORAGE =
        0xff4b915de3bf89a0d2a1d301569b3a87a2f3be71ab1df8b7923b532eae6ad200;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        IGedhoControl control,
        IGedhoVault vault,
        IGedhoQueue queue,
        IReportOracle oracle,
        IZkLighter lighter,
        IERC20 usdg,
        uint256 length
    ) GedhoAccess(control) {
        if (!_isGoodLength(length)) revert BadSeriesLength(length);
        VAULT = vault;
        QUEUE = queue;
        ORACLE = oracle;
        LIGHTER = lighter;
        USDG = usdg;
        LENGTH = uint64(length);
    }

    /// @dev Two series of at least one day never end on the same day, so their names differ.
    function _isGoodLength(uint256 length) private view returns (bool) {
        if (block.chainid == RobinhoodChain.CHAIN_ID) return length == P.SERIES_LENGTH;
        if (length < P.MIN_SERIES_LENGTH || length > P.SERIES_LENGTH) return false;
        return length % P.ROUND_LENGTH == 0;
    }

    /// @dev Nothing to set: the proxy only marks itself as initialized.
    function initialize() external override initializer {}

    // ---------------------------------------------------------------- upgrade

    function version()
        public
        pure
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (uint256)
    {
        return 1;
    }

    function fingerprint()
        public
        view
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (bytes32)
    {
        return keccak256(abi.encode(CONTROL, VAULT, QUEUE, ORACLE, LIGHTER, USDG, LENGTH));
    }

    // ---------------------------------------------------------------- views

    function transferAllowed(address from, address to) external view override returns (bool) {
        return _transferAllowed(from, to, address(VAULT), address(QUEUE), address(this));
    }

    function currentSeries() public view override returns (uint256) {
        return _s().currentSeries;
    }

    function seriesLength() public view override returns (uint64) {
        return LENGTH;
    }

    function seriesInfo(uint256 seriesId) external view override returns (Series memory) {
        return _s().series[seriesId];
    }

    function _s() internal pure returns (SeriesState storage s) {
        assembly ("memory-safe") {
            s.slot := SERIES_STORAGE
        }
    }

    function _current() internal view returns (Series storage s) {
        uint256 seriesId = _s().currentSeries;
        if (seriesId == 0) revert NoSeries();
        s = _s().series[seriesId];
    }

    /// @return hour Last hour that was reported. It is the current one.
    function _freshHour() internal view returns (uint64 hour) {
        hour = ORACLE.lastHour();
        if (block.timestamp >= hour + P.ROUND_LENGTH) revert ReportNotFresh(hour);
    }

    function _requireStillPosition() internal view {
        if (VAULT.openCommands().length != 0 || QUEUE.openRound() != 0) revert PositionMoving();
    }
}
