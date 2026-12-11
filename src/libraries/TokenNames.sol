// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice Names of the tokens of a market. Fix and Yield carry the UTC date on which the series ends.
library TokenNames {
    function vaultName(string memory label) internal pure returns (string memory) {
        return string.concat(label, " Gedho Vault");
    }

    function vaultSymbol(string memory label) internal pure returns (string memory) {
        return string.concat("gFV-", label);
    }

    function fixName(string memory label, uint256 maturity) internal pure returns (string memory) {
        return string.concat(label, " Gedho Fix-", dateText(maturity));
    }

    function fixSymbol(string memory label, uint256 maturity)
        internal
        pure
        returns (string memory)
    {
        return string.concat("gFIX-", label, "-", dateText(maturity));
    }

    function yieldName(string memory label, uint256 maturity)
        internal
        pure
        returns (string memory)
    {
        return string.concat(label, " Gedho Yield-", dateText(maturity));
    }

    function yieldSymbol(string memory label, uint256 maturity)
        internal
        pure
        returns (string memory)
    {
        return string.concat("gYIELD-", label, "-", dateText(maturity));
    }

    /// @notice Date as 17DEC2026.
    function dateText(uint256 timestamp) internal pure returns (string memory) {
        (uint256 year, uint256 month, uint256 day) = date(timestamp);
        return string.concat(
            day < 10 ? "0" : "", Strings.toString(day), _month(month), Strings.toString(year)
        );
    }

    /// @notice UTC date of a moment. Month and day start at 1.
    /// @dev Counts years from 1 March, so that the day of a leap year is the last one, in cycles of 400
    /// years. 719,468 days lie between 1 March of year 0 and 1 January 1970.
    function date(uint256 timestamp)
        internal
        pure
        returns (uint256 year, uint256 month, uint256 day)
    {
        uint256 shifted = timestamp / 1 days + 719_468;
        uint256 cycle = shifted / 146_097;
        uint256 dayOfCycle = shifted % 146_097;
        uint256 yearOfCycle =
            (dayOfCycle - dayOfCycle / 1460 + dayOfCycle / 36_524 - dayOfCycle / 146_096) / 365;
        uint256 dayOfYear = dayOfCycle - (365 * yearOfCycle + yearOfCycle / 4 - yearOfCycle / 100);
        uint256 monthFromMarch = (5 * dayOfYear + 2) / 153;

        day = dayOfYear - (153 * monthFromMarch + 2) / 5 + 1;
        month = monthFromMarch < 10 ? monthFromMarch + 3 : monthFromMarch - 9;
        year = cycle * 400 + yearOfCycle + (month <= 2 ? 1 : 0);
    }

    function _month(uint256 month) private pure returns (string memory) {
        bytes memory all = "JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC";
        bytes memory name = new bytes(3);
        for (uint256 i; i < 3; ++i) {
            name[i] = all[(month - 1) * 3 + i];
        }
        return string(name);
    }
}
