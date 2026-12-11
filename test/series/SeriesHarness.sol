// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoControl} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {SeriesBase} from "../../src/series/SeriesBase.sol";
import {SeriesWindDown} from "../../src/series/SeriesWindDown.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {VaultHarness} from "../vault/VaultHarness.sol";

/// @notice The series, with functions for tests.
/// @custom:oz-upgrades-unsafe-allow missing-initializer
contract SeriesHarness is SeriesWindDown {
    /// @notice `forge build --sizes` leaves out contracts with this name.
    bool public constant IS_TEST = true;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        IGedhoControl control,
        IGedhoVault vault,
        IGedhoQueue queue,
        IReportOracle oracle,
        IZkLighter lighter,
        IERC20 usdg,
        uint256 length
    ) SeriesBase(control, vault, queue, oracle, lighter, usdg, length) {}

    /// @dev Fee of the running series.
    function setFeeRate(uint256 rate) external {
        _current().feeRate = rate;
    }

    /// @dev A settlement with any numbers, without the vault. The next series needs a new reset.
    function setSettled(uint256 yieldUsdg, uint256 yieldUsdgFunded) external {
        Series storage s = _current();
        s.settled = true;
        s.yieldUsdg = yieldUsdg;
        s.yieldUsdgFunded = yieldUsdgFunded;
        VaultHarness(address(VAULT)).setReadyForSeries(false);
    }
}

/// @notice Stands for the queue, as far as a series reads it.
contract StandInQueue {
    uint64 public openRound;

    function setOpenRound(uint64 hour) external {
        openRound = hour;
    }
}

/// @notice Stands for the report oracle, as far as a series reads it.
contract StandInOracle {
    uint64 public lastHour;

    function setLastHour(uint64 hour) external {
        lastHour = hour;
    }
}
