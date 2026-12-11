// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoControl} from "../interfaces/IGedhoControl.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {SeriesBase} from "./SeriesBase.sol";
import {SeriesWindDown} from "./SeriesWindDown.sol";

/// @notice The series of one market. It runs behind a UUPS proxy. Fix and Yield tokens are not
/// upgradeable; they point at the proxy.
/// @custom:oz-upgrades-unsafe-allow missing-initializer
contract GedhoSeries is SeriesWindDown {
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
}
