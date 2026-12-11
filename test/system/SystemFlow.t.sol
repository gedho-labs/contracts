// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Book, EntryChoice, Series, Status} from "../../src/types/GedhoTypes.sol";
import {SystemSetup} from "./SystemSetup.sol";
import {SystemWorld} from "./SystemWorld.sol";

/// @notice The life of a market through the functions that people and bots call on chain.
contract SystemFlowTest is SystemSetup {
    SystemWorld internal world;
    address internal alice = makeAddr("gedho.alice");

    function setUp() public override {
        super.setUp();
        world = new SystemWorld(
            SystemWorld.Parts({
                vault: vault,
                oracle: oracle,
                queue: queue,
                series: series,
                lighter: lighter,
                feed: feed,
                pool: pool,
                usdg: usdg,
                asset: asset,
                operator: operator,
                reporter: reporter,
                admin: admin,
                timelock24: address(timelock24)
            })
        );
    }

    function test_theFirstShortOpens() public {
        world.start();
        assertEq(uint8(vault.status()), uint8(Status.Normal), "status");
        Book memory b = vault.book();
        assertGt(b.shortSize, 0, "short");
        assertApproxEqAbs(b.asset, b.shortSize, market.shortLot(), "asset");
    }

    function test_entryAndExitRounds() public {
        world.start();
        world.nextHour(0);
        EntryChoice memory shares;
        uint256 entry = world.requestEntry(alice, 1000e6, shares);
        world.nextHour(0);
        world.round(type(uint256).max);
        vm.prank(alice);
        (uint256 got,,) = queue.claimEntry(entry);
        assertGt(got, 0, "shares");
        assertEq(vault.balanceOf(alice), got);

        uint256 exit = world.requestExit(alice, got / 2);
        world.nextHour(0);
        world.round(type(uint256).max);
        world.nextHour(0);
        world.payFromLighter();
        uint256 paid = queue.claimExit(exit);
        assertGt(paid, 0, "paid");
        assertEq(uint8(vault.status()), uint8(Status.Normal), "status");
    }

    /// @dev A month of funding that the short receives, 3 cents for 1 ETH every hour.
    function test_aSeriesPaysItsYield() public {
        world.start();
        world.nextHour(0);
        EntryChoice memory shares;
        uint256 entry = world.requestEntry(alice, 10_000e6, shares);
        world.nextHour(0);
        world.round(type(uint256).max);
        vm.prank(alice);
        (uint256 got,,) = queue.claimEntry(entry);
        assertTrue(vault.readyForSeries(), "ready");

        uint256 id = series.openSeries();
        Series memory s = series.seriesInfo(id);
        vm.startPrank(alice);
        vault.approve(address(series), got);
        uint256 packs = got * 1e18 / s.sharesPerPack / 2;
        series.split(packs, alice);
        vm.stopPrank();

        world.passHours(_seriesLength() / 1 hours, 3e6);
        series.settle();
        world.payFromLighter();
        world.nextHour(0);
        world.payFromLighter();

        vm.startPrank(alice);
        uint256 usdgPaid = series.redeemYield(id, packs, alice);
        uint256 sharesBack = series.redeemFix(id, packs, alice);
        vm.stopPrank();
        assertGt(usdgPaid, 0, "Yield paid");
        assertGt(sharesBack, 0, "Fix paid");
        assertEq(ISeriesToken(s.fix).totalSupply(), 0);
    }
}
