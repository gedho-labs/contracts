// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {QueueBase} from "../../src/queue/QueueBase.sol";
import {QueueExits} from "../../src/queue/QueueExits.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {QueueAddresses} from "../../src/types/QueueState.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice The queue, with one view for tests.
/// @custom:oz-upgrades-unsafe-allow missing-initializer
contract QueueHarness is QueueExits {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(QueueAddresses memory a) QueueBase(a) {}

    function waitingValue() external view returns (uint256) {
        return _q().waitingValue;
    }
}

/// @notice Stands for the series, as far as the queue reads it.
contract StandInSeriesInfo {
    uint256 public currentSeries;
    Series internal _series;
    address internal _shares;

    function setSeries(uint64 maturity, bool settled) external {
        currentSeries = 1;
        _series.maturity = maturity;
        _series.settled = settled;
    }

    function seriesInfo(uint256) external view returns (Series memory) {
        return _series;
    }

    /// @notice A series that splits `shares` of FV into packs of new Fix and Yield.
    function openPacks(address shares, uint64 maturity, uint256 sharesPerPack) external {
        currentSeries = 1;
        _shares = shares;
        _series.fix = address(new MockToken("FIX", 18));
        _series.yield = address(new MockToken("YIELD", 18));
        _series.maturity = maturity;
        _series.sharesPerPack = sharesPerPack;
    }

    function split(uint256 packs, address to) external returns (uint256 locked) {
        locked = Math.mulDiv(_series.sharesPerPack, packs, 1e18, Math.Rounding.Ceil);
        IERC20(_shares).transferFrom(msg.sender, address(this), locked);
        MockToken(_series.fix).mint(to, packs);
        MockToken(_series.yield).mint(to, packs);
    }

    function beginWindDown() external {}
}
