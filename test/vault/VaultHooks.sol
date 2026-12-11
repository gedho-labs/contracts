// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice What tests set for both contracts of the code of the vault. Both harnesses inherit it after the
/// vault, so that this storage is also the same.
abstract contract VaultHooks {
    /// @notice `forge build --sizes` leaves out contracts with this name.
    bool public constant IS_TEST = true;

    uint256 internal goodPrice;
    uint256 internal poolPrice;
    bool internal poolPriceSet;
    uint256 internal reservedCapital;
    bool internal depositForbidden;
    bool internal latenessCounts;
    bool internal readyForSeries_;
    /// @dev The rules of the vault for readiness and deposits, instead of the hooks above.
    bool internal realRules;
    /// @dev Prices come from Chainlink and the pool, as in the vault, instead of the ones above.
    bool internal realPrice;
}
