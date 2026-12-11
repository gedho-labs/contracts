// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";

import {IGedhoSeries} from "../interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../interfaces/ISeriesToken.sol";

/// @notice Fix or Yield of one series. The contract that deploys it is the series.
contract SeriesToken is ERC20Permit, ISeriesToken {
    address public immutable override series;

    modifier onlySeries() {
        if (msg.sender != series) revert NotSeries();
        _;
    }

    constructor(string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
    {
        series = msg.sender;
    }

    function mint(address to, uint256 amount) external override onlySeries {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external override onlySeries {
        _burn(from, amount);
    }

    /// @dev Moves between users ask the series. Minting and burning do not.
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (!IGedhoSeries(series).transferAllowed(from, to)) revert Paused();
        }
        super._update(from, to, value);
    }

    function nonces(address owner)
        public
        view
        override(ERC20Permit, IERC20Permit)
        returns (uint256)
    {
        return super.nonces(owner);
    }
}
