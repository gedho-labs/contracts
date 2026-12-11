// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Vm} from "forge-std/Vm.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Command, CommandKind, HoldReason, Status} from "../../src/types/GedhoTypes.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {VaultFork} from "./VaultFork.sol";

interface IWETH9Guard {
    function deposit() external payable;
}

/// @notice guard() and emergencyExit() against the live Lighter, Chainlink and WETH/USDG pool of Robinhood
/// Chain: the orders and the cancellation reach the live contract, the asset is sold in the live pool,
/// and the money of a guard is deposited. The engine of Lighter does not run in a fork, so the checks
/// are on the requests that the contract queues.
contract VaultGuardForkTest is VaultFork {
    uint8 internal constant DEPOSIT = 61;
    uint8 internal constant CANCEL_ALL_ORDERS = 65;
    uint8 internal constant CREATE_ORDER = 67;
    /// @dev Short and asset of the vault, 0.06 ETH.
    uint256 internal constant SIZE = 0.06e18;

    MarketTerms internal terms;
    IERC20 internal weth;
    uint256 internal price;

    function setUp() public {
        _deployVault();
        vault.useRealPrice();
        terms = market.terms();
        weth = IERC20(terms.asset);
        _seedVault();
        price = _chainlink();
        // Two hours without reports: Chainlink and the pool still agree, since nothing moved.
        vm.warp(vm.getBlockTimestamp() + 2 hours + 1);
        _position(price * 2 / 3);
        // A vault that has only its seed has no short yet; this one has.
        vault.setBaseStatus(Status.Normal);
    }

    function _chainlink() internal view returns (uint256) {
        (, int256 answer,,,) = IAggregatorV3(terms.priceFeed).latestRoundData();
        return uint256(answer);
    }

    function _seedVault() internal {
        uint256 seed = terms.seedDeposit;
        vm.prank(address(LIGHTER));
        USDG.transfer(admin, seed);
        vm.startPrank(admin);
        USDG.approve(address(vault), seed);
        vault.seed();
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    /// @dev A short and an asset of `SIZE` whose price at 2x is `anchor`, so that the live price is 50%
    /// above it: far enough for a guard (36%) and for an emergency exit (48%).
    function _position(uint256 anchor) internal {
        uint256 value = Math.mulDiv(SIZE, anchor, market.valueScale());
        Book memory b;
        b.asset = SIZE;
        b.shortSize = SIZE;
        b.shortNotional = int256(value);
        // 2x: the equity of the short is half of its value.
        b.collateral = int256(value / 2);
        vault.setBook(b);
        vm.deal(address(this), SIZE);
        IWETH9Guard(address(weth)).deposit{value: SIZE}();
        weth.transfer(address(vault), SIZE);
    }

    /// @dev The types of the requests that the live Lighter queued during `fn`, in order.
    function _kinds(Vm.Log[] memory logs) internal pure returns (uint8[] memory kinds) {
        bytes32 topic = IZkLighter.NewPriorityRequest.selector;
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == RobinhoodChain.ZK_LIGHTER && logs[i].topics[0] == topic) {
                ++count;
            }
        }
        kinds = new uint8[](count);
        count = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != RobinhoodChain.ZK_LIGHTER || logs[i].topics[0] != topic) {
                continue;
            }
            (,, uint8 kind,,) = abi.decode(logs[i].data, (address, uint64, uint8, bytes, uint64));
            kinds[count++] = kind;
        }
    }

    function _least(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(
            amount,
            price * (10_000 - terms.swapToleranceBps),
            market.valueScale() * 10_000,
            Math.Rounding.Ceil
        );
    }

    // ---------------------------------------------------------------- guard

    function test_guardInTheLiveMarket() public {
        Book memory before = vault.book();
        uint256 cash = USDG.balanceOf(address(vault));
        vm.recordLogs();
        vault.guard(0);
        uint8[] memory kinds = _kinds(vm.getRecordedLogs());

        // The orders of the account are cancelled, one that only closes is sent, and the money is
        // deposited.
        assertEq(kinds.length, 3, "three requests");
        assertEq(kinds[0], CANCEL_ALL_ORDERS);
        assertEq(kinds[1], CREATE_ORDER);
        assertEq(kinds[2], DEPOSIT);

        uint256[] memory open = vault.openCommands();
        Command memory c = vault.command(open[open.length - 1]);
        assertEq(uint256(c.kind), uint256(CommandKind.Guard));
        assertTrue(c.sentByContract);
        assertGt(c.size, 0);
        assertLt(c.size, SIZE, "a part of the short");
        assertEq(c.assetTraded, c.size, "all of it sold");

        Book memory b = vault.book();
        assertEq(b.asset, before.asset - c.assetTraded);
        assertEq(weth.balanceOf(address(vault)), b.asset, "sold in the live pool");
        assertGe(c.usdgTraded, _least(c.assetTraded), "within the tolerance of Chainlink");
        assertEq(b.capitalCash, 0, "deposited");
        assertEq(b.collateral, before.collateral + int256(c.usdgTraded));
        assertEq(b.assetToSell, 0);
        assertEq(weth.allowance(address(vault), RobinhoodChain.UNISWAP_V3_SWAP_ROUTER), 0);
        assertEq(USDG.balanceOf(address(vault)), cash, "nothing of the sale is left in the vault");
        assertEq(vault.holdReasons(), HoldReason.GUARD);
    }

    function test_guardIsUsedOnceInTheLiveMarket() public {
        vault.guard(0);
        vm.expectRevert(IVaultErrors.AlreadyTriggered.selector);
        vault.guard(0);
    }

    // ---------------------------------------------------------------- emergency exit

    function test_emergencyExitInTheLiveMarket() public {
        Book memory before = vault.book();
        uint256 cash = USDG.balanceOf(address(vault));
        vm.recordLogs();
        vault.emergencyExit();
        uint8[] memory kinds = _kinds(vm.getRecordedLogs());

        // The money of the sale stays in the vault: no deposit.
        assertEq(kinds.length, 2, "two requests");
        assertEq(kinds[0], CANCEL_ALL_ORDERS);
        assertEq(kinds[1], CREATE_ORDER);

        uint256[] memory open = vault.openCommands();
        Command memory c = vault.command(open[open.length - 1]);
        assertEq(uint256(c.kind), uint256(CommandKind.EmergencyExit));
        assertEq(c.size, SIZE, "the whole short");
        assertEq(c.assetTraded, SIZE, "the whole asset");

        Book memory b = vault.book();
        assertEq(b.asset, 0);
        assertEq(weth.balanceOf(address(vault)), 0, "sold in the live pool");
        assertGe(c.usdgTraded, _least(SIZE), "within the tolerance of Chainlink");
        assertEq(b.capitalCash, c.usdgTraded, "the money stays");
        assertEq(USDG.balanceOf(address(vault)), cash + c.usdgTraded);
        assertEq(b.collateral, before.collateral);
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
    }

    /// @dev The same exit after a guard: the cancellation and the closing order go out again.
    function test_emergencyExitAfterAGuardInTheLiveMarket() public {
        vault.guard(0);
        // The guard brought the price at 2x up to the live price, so only a lower anchor allows an exit.
        _position(price * 2 / 3);
        vm.recordLogs();
        vault.emergencyExit();
        uint8[] memory kinds = _kinds(vm.getRecordedLogs());
        assertEq(kinds.length, 2);
        assertEq(kinds[0], CANCEL_ALL_ORDERS);
        assertEq(kinds[1], CREATE_ORDER);
        assertEq(vault.holdReasons(), HoldReason.EMERGENCY_EXIT);
    }

    // ---------------------------------------------------------------- close all

    function test_closeAllInTheLiveMarket() public {
        vm.recordLogs();
        vm.prank(admin);
        vault.closeAll();
        uint8[] memory kinds = _kinds(vm.getRecordedLogs());
        assertEq(kinds.length, 2);
        assertEq(kinds[0], CANCEL_ALL_ORDERS);
        assertEq(kinds[1], CREATE_ORDER);
        assertEq(vault.book().asset, SIZE, "sold by anyone afterwards");
    }

    /// @dev After a close the asset is sold in the live pool by anyone.
    function test_sellAfterACloseInTheLiveMarket() public {
        vm.prank(admin);
        vault.closeAll();
        uint256 usdg = vault.sellAfterTrigger(type(uint256).max, 0);
        assertGe(usdg, _least(SIZE));
        assertEq(weth.balanceOf(address(vault)), 0);
        assertEq(vault.book().capitalCash, usdg);
    }
}
