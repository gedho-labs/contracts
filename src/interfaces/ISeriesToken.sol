// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";

/// @notice Fix or Yield of one series. 18 decimals. Only GedhoSeries mints and burns.
interface ISeriesToken is IERC20Metadata, IERC20Permit {
    /// @notice Only the series contract can call this.
    error NotSeries();
    /// @notice The guardian paused every market. Moves between users wait.
    error Paused();

    /// @custom:caller series
    function mint(address to, uint256 amount) external;

    /// @custom:caller series
    function burn(address from, uint256 amount) external;

    /// @custom:caller view
    function series() external view returns (address);
}
