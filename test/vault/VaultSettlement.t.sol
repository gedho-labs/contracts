// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IGedhoVault, IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Book, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice Stands for the series, as far as the vault calls it.
contract StandInSeries {
    uint256 public payments;
    mapping(uint256 seriesId => uint256) public funded;

    function settle(IGedhoVault vault, uint256 seriesId, uint256 usdg) external returns (uint256) {
        return vault.settleSeries(seriesId, usdg);
    }

    function fundSeries(uint256 seriesId, uint256 usdg) external {
        ++payments;
        funded[seriesId] += usdg;
    }
}

/// @notice Vault of 10,020 FV at 1.004 USD. 10,000 FV are locked in the series. The box holds 40.08 USD.
abstract contract VaultSettlementSetup is VaultSetup {
    uint64 internal constant HOUR = 1_796_000_400;
    uint256 internal constant SHARES = 10_020e18;
    int256 internal constant FUNDING = 40.08e6;

    StandInSeries internal series;

    function setUp() public virtual override {
        super.setUp();
        _seed();
        usdg.mint(stranger, 20_000e6);
        vm.startPrank(stranger);
        usdg.approve(address(lighter), 20_000e6);
        lighter.gift(vault.lighterAccount(), 20_000e6);
        vm.stopPrank();
        vault.mint(address(series), SHARES - 20e18);
        Book memory b = vault.book();
        b.collateral = 10_006e6;
        vault.setBook(b);
        vault.setGoodPrice(1600e8);
        vault.setBaseStatus(Status.Normal);
        vault.applyFunding(HOUR, FUNDING);
        assertEq(vault.sharePrice(), 1.004e18);
    }

    function _addresses() internal override returns (VaultAddresses memory a) {
        series = new StandInSeries();
        a = super._addresses();
        a.series = address(series);
    }

    /// @dev Moves the capital of the vault to Lighter, and as much of the box to the vault.
    function _setCash(uint256 box, uint256 capital) internal {
        Book memory b = vault.book();
        int256 total = b.collateral + int256(b.capitalCash);
        int256 both = int256(b.boxCash) + b.boxReceivable;
        (b.boxCash, b.boxReceivable) = (box, both - int256(box));
        (b.capitalCash, b.collateral) = (capital, total - int256(capital));
        vault.setBook(b);
        deal(address(usdg), address(vault), box + capital);
    }

    function _settle(uint256 amount) internal returns (uint256 burned) {
        int256 nav = vault.nav();
        uint256 supply = vault.effectiveSupply();
        burned = series.settle(vault, 1, amount);
        // Exactly the payment leaves, and the others do not lose by it. They gain less than one share unit.
        assertEq(vault.nav(), nav - int256(amount));
        assertEq(vault.effectiveSupply(), supply - burned);
        assertGe(uint256(vault.nav()) * supply, uint256(nav) * (supply - burned));
        if (burned != 0) {
            assertLt(uint256(vault.nav()) * supply, uint256(nav) * (supply - burned + 1));
        }
    }

    function _checkBook(uint256 boxCash, int256 receivable, uint256 capital, int256 collateral)
        internal
        view
    {
        Book memory b = vault.book();
        assertEq(b.boxCash, boxCash, "boxCash");
        assertEq(b.boxReceivable, receivable, "boxReceivable");
        assertEq(b.capitalCash, capital, "capitalCash");
        assertEq(b.collateral, collateral, "collateral");
    }
}

contract VaultSettlementTest is VaultSettlementSetup {
    // ---------------------------------------------------------------- shares

    function test_burnsSharesOfTheSameValue() public {
        _setCash(40.08e6, 0);
        uint256 burned = _settle(40e6);
        assertEq(burned, uint256(40e36) / 1.004e18 + 1, "39.84 FV, rounded up");
        assertEq(vault.balanceOf(address(series)), 10_000e18 - burned);
        assertEq(vault.totalSupply(), SHARES - burned);
        assertEq(vault.sharePrice(), 1.004e18);
    }

    function test_eventsOfASettlement() public {
        _setCash(40.08e6, 0);
        uint256 burned = uint256(40e36) / 1.004e18 + 1;
        vm.expectEmit(address(vault));
        emit IERC20.Transfer(address(series), address(0), burned);
        vm.expectEmit(address(vault));
        emit IVaultEvents.SeriesPaid(1, 40e6, burned);
        Book memory b = vault.book();
        b.boxCash = 0.08e6;
        vm.expectEmit(address(vault));
        emit IVaultEvents.BookUpdated(b, 0.004e18, SHARES - burned, 1600e8);
        vm.expectEmit(address(usdg));
        emit IERC20.Transfer(address(vault), address(series), 40e6);
        assertEq(series.settle(vault, 1, 40e6), burned);
    }

    /// @dev Shares that are leaving in a round are not part of the price.
    function test_leavingSharesDoNotCount() public {
        _setCash(40.08e6, 0);
        Book memory empty;
        vault.setRoundBooks(empty, empty, 5010e18);
        assertEq(vault.sharePrice(), 2.008e18);
        assertEq(_settle(40e6), uint256(40e36) / 2.008e18 + 1);
    }

    function testFuzz_priceOfTheOthers(uint256 capital, uint256 box, uint256 usdgPaid) public {
        Book memory b;
        b.collateral = int256(bound(capital, 0, 30_000e6));
        box = bound(box, 1, 20_000e6);
        b.boxCash = box;
        vault.setBook(b);
        usdg.mint(address(vault), box);
        // Not more than the 10,000 FV in the series are worth.
        uint256 most = uint256(vault.nav()) * 10_000e18 / SHARES;
        usdgPaid = bound(usdgPaid, 0, box < most ? box : most);
        _settle(usdgPaid);
        assertEq(series.funded(1), usdgPaid);
    }

    function test_nothingToPay() public {
        Book memory b = vault.book();
        uint256 sent = usdg.balanceOf(address(vault));
        vm.expectEmit(address(vault));
        emit IVaultEvents.SeriesPaid(1, 0, 0);
        assertEq(_settle(0), 0);
        assertEq(abi.encode(vault.book()), abi.encode(b));
        assertEq(usdg.balanceOf(address(vault)), sent);
        assertEq(series.payments(), 0);
    }

    /// @dev The formula for the shares has no result here.
    function test_nothingToPayWhenNothingIsLeft() public {
        Book memory b = vault.book();
        (b.collateral, b.adjustment) = (0, -100e6);
        vault.setBook(b);
        assertLt(vault.nav(), 0);
        assertEq(series.settle(vault, 1, 0), 0);
    }

    // ---------------------------------------------------------------- money

    function test_paidFromTheBox() public {
        _setCash(40.05e6, 100e6);
        _settle(40e6);
        _checkBook(0.05e6, 0.03e6, 100e6, 9920e6);
        assertEq(usdg.balanceOf(address(series)), 40e6);
        assertEq(series.funded(1), 40e6);
        assertEq(series.payments(), 1);
    }

    /// @dev The capital pays what the box has at Lighter, and gets that instead.
    /// @dev Also capital that is kept for something else: nothing can be kept at that moment.
    function test_capitalPaysTheRest() public {
        _setCash(25e6, 100e6);
        vault.setReservedCapital(100e6);
        _settle(40e6);
        _checkBook(0, 0.08e6, 85e6, 9935e6);
        assertEq(usdg.balanceOf(address(series)), 40e6);
        assertEq(series.payments(), 1);
    }

    function test_capitalPaysEverything() public {
        _setCash(0, 40e6);
        _settle(40e6);
        _checkBook(0, 0.08e6, 0, 10_020e6);
        assertEq(series.funded(1), 40e6);
    }

    /// @dev The payment is measured against the value with the asset, 14,860.08 USD, and without the short,
    /// which gained nothing.
    function test_paidWithAPosition() public {
        _setCash(40.08e6, 0);
        Book memory b = vault.book();
        (b.asset, b.shortSize, b.shortNotional) = (3 * unit, 2 * unit, 3200e6);
        vault.setBook(b);
        assertEq(vault.nav(), 14_860.08e6);
        assertEq(_settle(40.08e6), 27_025_534_182_857_696_594);
    }

    /// @dev At the price now, not at the one the vault saw last.
    function test_paidAfterThePriceMoved() public {
        _setCash(40.08e6, 0);
        Book memory b = vault.book();
        (b.asset, b.shortSize, b.shortNotional) = (3 * unit, 2 * unit, 3200e6);
        vault.setBook(b);
        vault.recordBook();
        _setPrice(150_000);
        assertEq(vault.nav(), 14_760.08e6);
        assertEq(_settle(40.08e6), 27_208_633_015_539_211_170);
    }

    /// @dev After a liquidation Lighter holds nothing. The money of the sold asset still pays Yield.
    function test_paidAfterALiquidation() public {
        _setCash(0, 5000e6);
        Book memory b = vault.book();
        b.adjustment = -(b.collateral + b.boxReceivable);
        vault.setBook(b);
        vault.setBaseStatus(Status.NoShort);
        _settle(40e6);
        assertEq(series.funded(1), 40e6);
        b = vault.book();
        assertEq(b.boxReceivable, 0.08e6);
        assertEq(b.collateral + b.adjustment + b.boxReceivable, 0);
    }

    /// @dev A box that owes Lighter has more in the vault than it is worth.
    function test_boxThatOwesLighter() public {
        Book memory b = vault.book();
        (b.boxCash, b.boxReceivable) = (50e6, -10e6);
        vault.setBook(b);
        usdg.mint(address(vault), 50e6);
        series.settle(vault, 1, 40e6);
        _checkBook(10e6, -10e6, 14e6, 10_006e6);
    }

    /// @dev Money of the open round and gifts pay nothing.
    function test_otherMoneyStays() public {
        _setCash(40.08e6, 0);
        Book memory entry;
        entry.capitalCash = 500e6;
        vault.setRoundBooks(entry, entry, 0);
        usdg.mint(address(vault), 1003e6);
        _settle(40e6);
        assertEq(usdg.balanceOf(address(vault)), 1003.08e6);
        (Book memory x, Book memory y) = vault.roundBooks();
        assertEq(x.capitalCash + y.capitalCash, 1000e6);
    }

    // ---------------------------------------------------------------- conditions

    function test_onlyTheSeries() public {
        address[3] memory others = [stranger, admin, address(vault)];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(IVaultErrors.NotSeries.selector);
            vm.prank(others[i]);
            vault.settleSeries(1, 0);
        }
    }

    function test_statusThatAllowsIt() public {
        vault.setBaseStatus(Status.NoShort);
        _setCash(40.08e6, 0);
        _settle(40e6);
    }

    function test_statusThatForbidsIt() public {
        _setCash(40.08e6, 0);
        Status[3] memory others = [Status.Held, Status.Emergency, Status.WindDown];
        for (uint256 i; i < others.length; ++i) {
            if (others[i] == Status.Held) vault.setHeld(true);
            else vault.setBaseStatus(others[i]);
            vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, others[i]));
            series.settle(vault, 1, 40e6);
            vault.setHeld(false);
        }
    }

    function test_notMoreThanTheBox() public {
        _setCash(40.08e6, 1000e6);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.BoxTooSmall.selector, 40.08e6));
        series.settle(vault, 1, 40.08e6 + 1);
        _settle(40.08e6);
    }

    function test_needsANewReset() public {
        vault.setReadyForSeries(true);
        series.settle(vault, 1, 0);
        assertFalse(vault.readyForSeries());
    }
}
