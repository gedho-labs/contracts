// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MockOracle} from "../../mocks/MockOracle.sol";

contract MockOracleTest is Test {
    uint80 internal constant PHASE = 1 << 64;

    MockOracle internal feed;

    function setUp() public {
        vm.warp(1_796_000_400);
        feed = new MockOracle(1600e8);
    }

    function _latest() private view returns (uint80 id, int256 answer, uint256 updatedAt) {
        (id, answer,, updatedAt,) = feed.latestRoundData();
    }

    function test_earlierRoundsAreKept() public {
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + 1 hours);
        feed.push(1700e8);
        (uint80 id, int256 answer, uint256 updatedAt) = _latest();
        assertEq(id, PHASE | 2);
        assertEq(answer, 1700e8);
        assertEq(updatedAt, start + 1 hours);
        (, answer,, updatedAt,) = feed.getRoundData(id - 1);
        assertEq(answer, 1600e8);
        assertEq(updatedAt, start);
    }

    function test_priceGetsOldByItself() public {
        vm.warp(vm.getBlockTimestamp() + 25 hours + 1);
        (, int256 answer, uint256 updatedAt) = _latest();
        assertEq(answer, 1600e8);
        assertEq(vm.getBlockTimestamp() - updatedAt, 25 hours + 1);
    }

    function test_priceCanBePushedAsOld() public {
        feed.pushAt(1500e8, vm.getBlockTimestamp() - 26 hours);
        (, int256 answer, uint256 updatedAt) = _latest();
        assertEq(answer, 1500e8);
        assertEq(updatedAt, vm.getBlockTimestamp() - 26 hours);
    }

    function test_badAnswers() public {
        feed.push(0);
        (, int256 answer,) = _latest();
        assertEq(answer, 0);
        feed.push(-1);
        (, answer,) = _latest();
        assertEq(answer, -1);
    }

    function test_unknownRoundOfAKnownPhaseIsEmpty() public view {
        (uint80 id, int256 answer,, uint256 updatedAt,) = feed.getRoundData(PHASE | 2);
        assertEq(id, PHASE);
        assertEq(answer, 0);
        assertEq(updatedAt, 0);
        (, answer,, updatedAt,) = feed.getRoundData(PHASE);
        assertEq(updatedAt, 0);
    }

    function test_unknownPhaseFails() public {
        vm.expectRevert("no such phase");
        feed.getRoundData(1);
        vm.expectRevert("no such phase");
        feed.getRoundData(2 * PHASE | 1);
    }

    function test_newPhaseStartsAgain() public {
        feed.push(1650e8);
        feed.startPhase(1700e8);
        (uint80 id, int256 answer,) = _latest();
        assertEq(id, 2 * PHASE | 1);
        assertEq(answer, 1700e8);
        assertEq(feed.phaseId(), 2);
        (, answer,,,) = feed.getRoundData(PHASE | 2);
        assertEq(answer, 1650e8);
        (,,, uint256 updatedAt,) = feed.getRoundData(PHASE | 3);
        assertEq(updatedAt, 0, "the last round of the old phase has no successor");
    }

    function test_feedCanFail() public {
        feed.setBroken(true);
        vm.expectRevert("broken");
        feed.latestRoundData();
        vm.expectRevert("broken");
        feed.getRoundData(PHASE | 1);
    }
}
