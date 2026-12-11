// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Book, Command, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInQueue} from "./StandInQueue.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice A vault at 2x worth 10,000 USD, one FV for one USD, the asset at 1,600 USD.
abstract contract VaultEntrySetup is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;
    uint256 internal constant PRICE = 1600e8;
    uint256 internal constant TOLERANCE = 10_000;

    StandInQueue internal standIn;
    address internal queue;
    uint256 internal lot;
    uint256 internal scale;

    function setUp() public virtual override {
        super.setUp();
        lot = market.shortLot();
        scale = market.valueScale();
        _seed();
        vault.setGoodPrice(PRICE);
        vault.setBaseStatus(Status.Normal);
        _setPosition(10_000e6);
        vm.warp(HOUR + 10 minutes);
    }

    function _addresses() internal virtual override returns (VaultAddresses memory a) {
        a = super._addresses();
        queue = _queueAddress(a);
        a.queue = queue;
    }

    /// @dev Called last, so that the vault is the next contract created.
    function _queueAddress(VaultAddresses memory) internal virtual returns (address) {
        standIn = new StandInQueue();
        return address(standIn);
    }

    /// @dev Asset and short of two thirds of `nav`, the rest at Lighter. One FV for one USD.
    function _setPosition(uint256 nav) internal {
        uint256 size = Math.mulDiv(nav, 2 * scale, 3 * PRICE) / lot * lot;
        Book memory b;
        b.asset = size;
        b.shortSize = size;
        b.shortNotional = int256(Math.mulDiv(size, PRICE, scale));
        b.collateral = int256(nav) - b.shortNotional;
        vault.setBook(b);
        deal(address(asset), address(vault), size);
        uint256 shares = uint256(vault.nav()) * 1e12;
        vault.mint(makeAddr("gedho.holder"), shares - vault.totalSupply());
    }

    /// @dev Tokens of the queue, allowed to the vault.
    function _fund(uint256 usdgAmount, uint256 assetAmount) internal {
        usdg.mint(queue, usdgAmount);
        asset.mint(queue, assetAmount);
        vm.startPrank(queue);
        usdg.approve(address(vault), usdgAmount);
        asset.approve(address(vault), assetAmount);
        vm.stopPrank();
    }

    function _begin(uint256 usdgAmount, uint256 assetAmount)
        internal
        returns (uint256 commandId, uint256 value, uint256 price)
    {
        _fund(usdgAmount, assetAmount);
        vm.prank(queue);
        return vault.beginEntry(HOUR, usdgAmount, assetAmount);
    }

    function _entry() internal view returns (Book memory e) {
        (e,) = vault.roundBooks();
    }

    function _command() internal view returns (Command memory) {
        return vault.command(vault.entryCommand());
    }

    /// @dev Trades the asset of the command at `swapPrice` and fills `lots` of its short at `fillPrice`.
    function _execute(uint256 lots, uint256 fillPrice, uint256 swapPrice) internal {
        Command memory c = _command();
        uint256 amount = c.assetLimit;
        if (c.sellsAsset) {
            uint256 got = Math.mulDiv(amount, swapPrice, scale);
            vault.tradeEntryAsset(true, amount, got);
            deal(address(asset), address(vault), asset.balanceOf(address(vault)) - amount);
            deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + got);
        } else {
            uint256 cost = Math.mulDiv(amount, swapPrice, scale, Math.Rounding.Ceil);
            vault.tradeEntryAsset(false, amount, cost);
            deal(address(asset), address(vault), asset.balanceOf(address(vault)) + amount);
            deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) - cost);
        }
        // Anyone sends the collateral before the short opens.
        try vault.depositCollateral() {} catch {}
        uint256 size = Math.min(lots * lot, c.size);
        vault.fillEntry(size, Math.mulDiv(size, fillPrice, scale), true);
    }

    /// @dev After the report anyone trades what the filled short needs, as swapForCommand() allows.
    function _tradeToNeed(uint256 swapPrice) internal {
        Book memory e = _entry();
        Book memory v = vault.book();
        if (v.shortSize == 0) return;
        uint256 need = Math.mulDiv(e.shortSize, v.asset, v.shortSize, Math.Rounding.Ceil);
        if (e.asset > need) {
            uint256 amount = e.asset - need;
            uint256 got = Math.mulDiv(amount, swapPrice, scale);
            vault.tradeEntryAsset(true, amount, got);
            deal(address(asset), address(vault), asset.balanceOf(address(vault)) - amount);
            deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + got);
        } else if (need > e.asset) {
            uint256 amount = Math.min(need - e.asset, Math.mulDiv(e.capitalCash, scale, swapPrice));
            uint256 cost = Math.mulDiv(amount, swapPrice, scale, Math.Rounding.Ceil);
            if (cost > e.capitalCash) return;
            vault.tradeEntryAsset(false, amount, cost);
            deal(address(asset), address(vault), asset.balanceOf(address(vault)) + amount);
            deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) - cost);
        }
    }

    function _leaving() internal view returns (Book memory l) {
        (, l) = vault.roundBooks();
    }

    /// @dev Closes `lots` of the exit short at `fillPrice`, or all of it, and sells the asset of the
    /// closed part at `swapPrice`, as swapForCommand() allows after the report.
    function _closeExit(uint256 lots, uint256 fillPrice, uint256 swapPrice) internal {
        uint256 size = vault.command(vault.exitCommand()).size;
        if (lots != type(uint256).max) size = Math.min(lots * lot, size);
        Book memory l = _leaving();
        uint256 sold = l.shortSize == 0 ? l.asset : Math.mulDiv(l.asset, size, l.shortSize);
        vault.fillExit(size, Math.mulDiv(size, fillPrice, scale, Math.Rounding.Ceil), true);
        _sellExit(sold, swapPrice);
    }

    function _sellExit(uint256 amount, uint256 swapPrice) internal {
        uint256 got = Math.mulDiv(amount, swapPrice, scale);
        vault.sellExitAsset(amount, got);
        deal(address(asset), address(vault), asset.balanceOf(address(vault)) - amount);
        deal(address(usdg), address(vault), usdg.balanceOf(address(vault)) + got);
    }

    function _allFilled() internal view returns (uint256) {
        return _command().size / lot;
    }

    function _swapTolerance() internal view returns (uint256) {
        return TOLERANCE + terms.swapToleranceBps;
    }
}
