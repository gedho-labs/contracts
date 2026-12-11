// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoMarkets} from "../../src/interfaces/IGedhoMarkets.sol";
import {GedhoMarkets} from "../../src/market/GedhoMarkets.sol";
import {QueueSetup} from "../queue/QueueSetup.sol";

contract CloseZap {
    address public vault;

    constructor(address vault_) {
        vault = vault_;
    }

    function sharePool() external pure returns (address) {
        return address(0);
    }
}

/// @notice Marking a market closed only hides it. Exit and claim still run on its contracts.
contract MarketsCloseTest is QueueSetup {
    GedhoMarkets internal list;

    function setUp() public override {
        super.setUp();
        list = new GedhoMarkets(control);
        address zap = address(new CloseZap(address(vault)));
        vm.prank(admin);
        list.add(
            IGedhoMarkets.Set({
                market: address(market),
                vault: address(vault),
                queue: address(q),
                series: address(seriesInfo),
                oracle: address(oracle),
                codec: address(codec),
                zap: zap
            })
        );
    }

    function test_exitAndClaimAfterClose() public {
        uint256 shares = 100e18;
        vault.mint(alice, shares);
        vm.prank(admin);
        list.close(1);
        assertEq(list.activeCount(), 0);
        (, bool closed) = list.get(1);
        assertTrue(closed);

        vm.startPrank(alice);
        vault.approve(address(q), shares);
        uint256 id = q.requestExit(shares, alice);
        vm.stopPrank();
        assertGt(id, 0);
        assertEq(q.exitRequest(id).owner, alice);
        assertEq(q.exitRequest(id).shares, shares);
    }
}
