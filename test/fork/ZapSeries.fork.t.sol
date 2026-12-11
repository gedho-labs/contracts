// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoZap} from "../../src/interfaces/IGedhoZap.sol";
import {EntryChoice, EntryPayout, Series} from "../../src/types/GedhoTypes.sol";
import {ZapFork} from "./ZapFork.sol";

/// @notice Locking the income of FV and buying Yield back to leave, in the live Yield pool.
contract ZapSeriesForkTest is ZapFork {
    Series internal s;

    function setUp() public override {
        super.setUp();
        s = _seriesWithPool(200e6);
    }

    /// @dev The entry is claimed first; the FV that is not split stays with the owner.
    function test_lockIncomeClaimsFirst() public {
        fv.mint(address(queue), 500e18);
        uint256 id = queue.addFinalEntry(alice, 500e18);
        uint256 locked = packs.previewSplit(400e18);
        _approveZap(alice, IERC20(address(fv)), locked);

        vm.prank(alice);
        uint256 usdgOut = zap.lockIncome(id, 400e18, 1.5e6, block.timestamp, _noPermit());

        assertEq(IERC20(s.fix).balanceOf(alice), 400e18);
        assertEq(IERC20(s.yield).balanceOf(alice), 0);
        assertEq(USDG.balanceOf(alice), usdgOut);
        assertGe(usdgOut, 1.5e6);
        assertLe(usdgOut, 1.6e6, "at most $0.0040 a Yield");
        assertEq(fv.balanceOf(alice), 500e18 - locked);
        _zapIsEmpty();
    }

    function test_lockIncomeBelowTheLeast() public {
        fv.mint(alice, 400e18);
        _approveZap(alice, IERC20(address(fv)), 400e18);
        vm.prank(alice);
        vm.expectPartialRevert(IGedhoZap.ReceivedTooLittle.selector);
        zap.lockIncome(0, 400e18, 1.7e6, block.timestamp, _noPermit());
    }

    function test_lockIncomeOnlyForTheOwner() public {
        uint256 id = queue.addFinalEntry(alice, 1);
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.NotRequestOwner.selector, id));
        zap.lockIncome(id, 1, 0, block.timestamp, _noPermit());
    }

    /// @dev An entry that chose more than FV is carried out by the queue, not here.
    function test_lockIncomeOnlyForAnEntryOfShares() public {
        _usdg(alice, 100e6);
        vm.startPrank(alice);
        USDG.approve(address(queue), 100e6);
        uint256 id = queue.requestEntry(100e6, 0, alice, EntryChoice(EntryPayout.FixAndYield, 1, 0));
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.ChoiceNotShares.selector, id));
        zap.lockIncome(id, 1, 0, block.timestamp, _noPermit());
        vm.stopPrank();
    }

    function test_deadline() public {
        vm.expectRevert(IGedhoZap.Expired.selector);
        zap.lockIncome(0, 1, 0, block.timestamp - 1, _noPermit());
    }

    /// @dev Yield bought back from the pool joins the Fix, and all of the FV asks to leave. The pool holds
    /// only the Yield sold into it, so less is bought back.
    function test_buyBackAndExit() public {
        _lockIncome(400e18);
        _usdg(alice, 10e6);
        _approveZap(alice, USDG, 10e6);
        _approveZap(alice, IERC20(s.fix), 300e18);
        uint256 usdgBefore = USDG.balanceOf(alice);

        vm.prank(alice);
        (uint256 cost, uint256 requestId) =
            zap.buyBackAndExit(300e18, 10e6, block.timestamp, _noPermit(), _noPermit());

        assertGt(cost, 0);
        assertEq(USDG.balanceOf(alice), usdgBefore - cost);
        assertEq(IERC20(s.fix).balanceOf(alice), 100e18);
        assertEq(queue.exitShares(requestId), 300e18 * s.sharesPerPack / 1e18);
        assertEq(queue.entryRequest(requestId).owner, alice);
        _zapIsEmpty();
    }

    function test_buyBackCostsAtMost() public {
        _lockIncome(400e18);
        _usdg(alice, 1e6);
        _approveZap(alice, USDG, 1e6);
        _approveZap(alice, IERC20(s.fix), 300e18);
        vm.prank(alice);
        vm.expectRevert();
        zap.buyBackAndExit(300e18, 1e6, block.timestamp, _noPermit(), _noPermit());
    }

    function test_buyBackWithoutAPool() public {
        packs.open(1e18, uint64(block.timestamp + 30 days));
        vm.expectRevert(abi.encodeWithSelector(IGedhoZap.NoPool.selector, 2));
        zap.buyBackAndExit(1, 1, block.timestamp, _noPermit(), _noPermit());
    }

    function _lockIncome(uint256 amount) private {
        fv.mint(alice, packs.previewSplit(amount));
        _approveZap(alice, IERC20(address(fv)), packs.previewSplit(amount));
        vm.prank(alice);
        zap.lockIncome(0, amount, 0, block.timestamp, _noPermit());
    }
}
