// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {TokenNames} from "../../src/libraries/TokenNames.sol";

contract TokenNamesTest is Test {
    /// @dev 17 December 2026, 00:00 UTC.
    uint256 internal constant DEC_17 = 1_797_465_600;

    function test_names() public pure {
        assertEq(TokenNames.fixName("ETH", DEC_17), "ETH Gedho Fix-17DEC2026");
        assertEq(TokenNames.fixSymbol("ETH", DEC_17), "gFIX-ETH-17DEC2026");
        assertEq(TokenNames.yieldName("ETH", DEC_17), "ETH Gedho Yield-17DEC2026");
        assertEq(TokenNames.yieldSymbol("ETH", DEC_17), "gYIELD-ETH-17DEC2026");
    }

    function test_namesOfAVault() public pure {
        assertEq(TokenNames.vaultName("ETH"), "ETH Gedho Vault");
        assertEq(TokenNames.vaultSymbol("ETH"), "gFV-ETH");
        assertEq(TokenNames.vaultName("1000PEPE"), "1000PEPE Gedho Vault");
        assertEq(TokenNames.vaultSymbol("1000PEPE"), "gFV-1000PEPE");
    }

    function test_namesOfOtherMarkets() public pure {
        assertEq(TokenNames.fixName("BTC", DEC_17), "BTC Gedho Fix-17DEC2026");
        assertEq(TokenNames.fixSymbol("BTC", DEC_17), "gFIX-BTC-17DEC2026");
        assertEq(TokenNames.yieldName("S", DEC_17), "S Gedho Yield-17DEC2026");
        assertEq(TokenNames.yieldSymbol("1000PEPE", DEC_17), "gYIELD-1000PEPE-17DEC2026");
    }

    function test_theDayIsUtc() public pure {
        assertEq(TokenNames.dateText(DEC_17 - 1), "16DEC2026");
        assertEq(TokenNames.dateText(DEC_17 + 1 days - 1), "17DEC2026");
        assertEq(TokenNames.dateText(DEC_17 + 1 days), "18DEC2026");
    }

    function test_everyMonth() public pure {
        string[12] memory first = [
            "05JAN2027",
            "05FEB2027",
            "05MAR2027",
            "05APR2027",
            "05MAY2027",
            "05JUN2027",
            "05JUL2027",
            "05AUG2027",
            "05SEP2027",
            "05OCT2027",
            "05NOV2027",
            "05DEC2027"
        ];
        uint8[12] memory length = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
        uint256 at = DEC_17 + 19 days;
        for (uint256 i; i < 12; ++i) {
            assertEq(TokenNames.dateText(at), first[i]);
            at += uint256(length[i]) * 1 days;
        }
    }

    function test_leapDays() public pure {
        assertEq(TokenNames.dateText(0), "01JAN1970");
        assertEq(TokenNames.dateText(951_782_400), "29FEB2000");
        assertEq(TokenNames.dateText(951_868_800), "01MAR2000");
        assertEq(TokenNames.dateText(1_835_395_200), "29FEB2028");
        // 2100 is not a leap year.
        assertEq(TokenNames.dateText(4_107_456_000), "28FEB2100");
        assertEq(TokenNames.dateText(4_107_542_400), "01MAR2100");
    }

    /// @dev Walks through every day from 1970 to 2199.
    function test_calendar() public pure {
        uint8[12] memory length = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
        uint256 at;
        for (uint256 year = 1970; year < 2200; ++year) {
            bool leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
            for (uint256 month = 1; month <= 12; ++month) {
                uint256 last = month == 2 && leap ? 29 : length[month - 1];
                for (uint256 day = 1; day <= last; ++day) {
                    (uint256 y, uint256 m, uint256 d) = TokenNames.date(at);
                    require(y == year && m == month && d == day, "wrong date");
                    at += 1 days;
                }
            }
        }
    }

    /// @dev Two series of a market end at least a day apart, so all their names differ.
    function testFuzz_namesDiffer(uint256 maturity, uint256 later, uint256 seed) public pure {
        maturity = bound(maturity, DEC_17, DEC_17 + 36_500 days);
        later = bound(later, maturity + 1 days, maturity + 3650 days);
        string memory label = _label(seed);
        bytes32[8] memory names = [
            keccak256(bytes(TokenNames.fixName(label, maturity))),
            keccak256(bytes(TokenNames.fixName(label, later))),
            keccak256(bytes(TokenNames.fixSymbol(label, maturity))),
            keccak256(bytes(TokenNames.fixSymbol(label, later))),
            keccak256(bytes(TokenNames.yieldName(label, maturity))),
            keccak256(bytes(TokenNames.yieldName(label, later))),
            keccak256(bytes(TokenNames.yieldSymbol(label, maturity))),
            keccak256(bytes(TokenNames.yieldSymbol(label, later)))
        ];
        for (uint256 i; i < names.length; ++i) {
            for (uint256 j = i + 1; j < names.length; ++j) {
                assertNotEq(names[i], names[j]);
            }
        }
    }

    /// @dev Two markets with different labels never share a name.
    function testFuzz_marketsDiffer(uint256 maturity, uint256 a, uint256 b) public pure {
        maturity = bound(maturity, DEC_17, DEC_17 + 36_500 days);
        (string memory x, string memory y) = (_label(a), _label(b));
        vm.assume(keccak256(bytes(x)) != keccak256(bytes(y)));
        assertNotEq(TokenNames.fixSymbol(x, maturity), TokenNames.fixSymbol(y, maturity));
        assertNotEq(TokenNames.yieldName(x, maturity), TokenNames.yieldName(y, maturity));
        assertNotEq(TokenNames.vaultSymbol(x), TokenNames.vaultSymbol(y));
    }

    /// @dev 1 to 8 capital letters or digits.
    function _label(uint256 seed) private pure returns (string memory) {
        bytes memory all = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        bytes memory label = new bytes(seed % 8 + 1);
        for (uint256 i; i < label.length; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            label[i] = all[seed % all.length];
        }
        return string(label);
    }
}
