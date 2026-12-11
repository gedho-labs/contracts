// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";

/// @notice The general parameters fit together. Those of a market are checked by GedhoMarket.
contract GedhoParametersTest is Test {
    function test_sharePriceScaleGivesEighteenDecimals() public pure {
        assertEq(10_000e6 * P.SHARE_PRICE_SCALE / 10_000e18, 1e18);
    }

    function test_roundFitsInItsHour() public pure {
        assertLt(P.ROUND_CLOSE_START, P.ROUND_CLOSE_END);
        assertLt(P.ROUND_CLOSE_END, P.ROUND_ORDER_DEADLINE);
        assertLt(P.MIN_COMMAND_TIME, P.COMMAND_LIFETIME);
        assertLt(P.COMMAND_LIFETIME, P.ROUND_LENGTH);
        assertLt(P.ROUND_ORDER_DEADLINE, P.ROUND_LENGTH);
        assertLt(P.ROUND_LENGTH, P.REPORT_LATE_AFTER);
        assertLt(P.REPORT_LATE_AFTER, P.OPERATOR_SILENT_AFTER);
        assertLt(P.OPERATOR_SILENT_AFTER, P.WIND_DOWN_AFTER);
    }

    function test_fundingWindows() public pure {
        assertEq(P.FUNDING_RING, P.FUNDING_WINDOW_MONTH + 1);
        assertEq(P.FUNDING_WINDOW_MONTH * P.ROUND_LENGTH, P.SERIES_LENGTH);
    }
}
