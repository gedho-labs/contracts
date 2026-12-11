// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {console2} from "forge-std/console2.sol";

import {SystemChecks} from "./SystemChecks.sol";

/// @notice The hours of ETH on Lighter of Robinhood Chain since its first funding, 26 June 2026: price and
/// funding of every hour, with people entering, leaving, splitting and redeeming along the way.
/// `python3 tools/lighter_history.py` writes the file.
contract SystemReplayTest is SystemChecks {
    string internal constant FILE = "test/fixtures/lighter-eth-1h.json";

    function _startPrice() internal view override returns (uint32) {
        return uint32(vm.parseJsonUint(vm.readFile(FILE), ".close[0]"));
    }

    function test_lighterHistory() public {
        string memory json = vm.readFile(FILE);
        uint256[] memory high = vm.parseJsonUintArray(json, ".high");
        uint256[] memory close = vm.parseJsonUintArray(json, ".close");
        int256[] memory funding = vm.parseJsonIntArray(json, ".funding");
        uint256 startPrice = vault.sharePrice();
        // Thousands of hours need more gas than one test may use.
        vm.pauseGasMetering();

        for (uint256 i = 1; i < close.length; ++i) {
            // The worst moment of the hour for a short.
            handler.setPrice(uint32(high[i]));
            handler.setPrice(uint32(close[i]));
            assertTrue(handler.nextHour(funding[i]), "hourly report");
            _life(i);
            if (i % 24 == 0) _checkAll();
        }
        _checkAll();

        uint256 endPrice = vault.sharePrice();
        console2.log("hours", close.length);
        console2.log("share price at the start", startPrice);
        console2.log("share price at the end", endPrice);
        console2.log("fee charged", handler.feesCharged(), "sent", handler.feesSent());
        _log();
        assertEq(handler.liquidations(), 0, "liquidated");
        assertGt(endPrice, startPrice, "funding was mostly positive");
        assertGe(handler.done("settled"), 4, "settled");
        assertGe(handler.done("round final") + handler.done("late round final"), 100, "rounds");
        assertGt(handler.done("entry claimed"), 0, "entry claimed");
        assertGt(handler.done("exit claimed"), 0, "exit claimed");
        assertGt(handler.done("split done"), 0, "split");
        assertGt(handler.done("merge done"), 0, "merge");
        assertGt(handler.done("Yield redeemed"), 0, "Yield redeemed");
        assertGt(handler.done("Fix redeemed"), 0, "Fix redeemed");
        assertGt(handler.feesSent() + handler.feesCharged(), 0, "fee");
    }

    /// @dev What people and anyone do in hour `i`, the same in every run. Each day another person.
    function _life(uint256 i) private {
        uint256 who = i / 24;
        // The operator answers every rise of the price that needs a smaller short.
        handler.position(0, 100);
        if (i % 24 == 1) handler.enter(who, 1000e6 + (i * 7919 % 19_000) * 1e6);
        if (i % 24 == 5 && who % 2 == 0) handler.leave(who + 1, 20);
        if (i % 6 == 0) handler.runRound(i % 12 == 0 ? 100 : 50);
        if (i % 24 == 2) {
            // After a settlement the operator brings the position back to 2x before the next series.
            uint256 id = series.currentSeries();
            if (id != 0 && series.seriesInfo(id).settled) handler.position(3, 100);
            handler.series(1);
        }
        if (i % 24 == 3) handler.split(who + 2, i * 1e15);
        if (i % 72 == 7) handler.merge(who + 2, i * 1e14);
        if (i % 24 == 12) handler.claimAll();
        if (i % 24 == 20) handler.redeem(who);
        if (i % 72 == 30) handler.money(uint8(i));
        if (i % 120 == 50) handler.position(1, 100);
    }

    function _log() private view {
        bytes32[10] memory names = [
            bytes32("round final"),
            "late round final",
            "entry claimed",
            "exit claimed",
            "series opened",
            "settled",
            "split done",
            "merge done",
            "Yield redeemed",
            "Fix redeemed"
        ];
        for (uint256 i; i < names.length; ++i) {
            console2.log(string(abi.encodePacked(names[i])), handler.done(names[i]));
        }
        bytes32[4] memory actions = [bytes32("open series"), "settle", "split", "merge"];
        for (uint256 i; i < actions.length; ++i) {
            console2.log(string(abi.encodePacked(actions[i])));
            console2.logBytes4(handler.lastRefusal(actions[i]));
        }
    }
}
