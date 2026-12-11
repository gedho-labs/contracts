// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {VaultState} from "../types/VaultState.sol";
import {WindDownLighter} from "./WindDownLighter.sol";

/// @notice Anyone sells the asset of the vault in parts during the first 30 days, near Chainlink. What is
/// left after them is shared as it is.
abstract contract WindDownSale is WindDownLighter {
    /// @dev The USDG is not booked: it is shared like every other arrival.
    function windDownSell(uint256 maxAsset, uint256 minOut)
        external
        override
        onlyVault
        nonReentrant
        returns (uint256 usdg)
    {
        _requireWindDown();
        if (_assetShared()) revert AssetShared();
        VaultState storage s = _state();
        uint256 amount = Math.min(maxAsset, s.vault.asset);
        if (amount == 0) revert NothingToDo();
        uint256 price = _assetPrice();
        uint256 spent;
        (spent, usdg) = _swap(true, amount, Math.max(minOut, _leastForSale(amount, price)));
        s.vault.asset -= spent;
        emit Swapped(0, true, spent, usdg, price);
        _recordBook();
    }
}
