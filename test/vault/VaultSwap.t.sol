// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IUniswapV3Factory, IUniswapV3Periphery} from "../../src/interfaces/IUniswapV3.sol";
import {Book, Command, CommandKind, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ExtensionHarness} from "./ExtensionHarness.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice swapForCommand: only in the pool of the market, at most `swapToleranceBps` (1.5%) worse
/// than Chainlink, and no more than the command allows. Chainlink and the pool are at 1,600 USD, and the
/// pool is deep, so a trade moves its price by less than 0.01% and pays its fee of 0.01%.
contract VaultSwapTest is VaultSetup {
    uint256 internal constant PRICE = 1600e8;

    address internal operator = makeAddr("gedho.operator");

    function setUp() public override {
        super.setUp();
        vault.useRealPrice();
        vault.forceOperator(operator, true);
        usdg.mint(address(pool), 1e15);
        asset.mint(address(pool), 1e30);
    }

    // ---------------------------------------------------------------- setup

    /// @dev A command of the vault that sells `limit` of its 2 units.
    function _vaultSale(uint256 limit) internal returns (uint256) {
        Book memory b;
        b.asset = 2 * unit;
        b.shortSize = 2 * unit;
        vault.setBook(b);
        asset.mint(address(vault), b.asset);
        return _issue(CommandKind.Adjust, true, limit, false);
    }

    /// @dev An entry with `cash` USDG and `held` asset, whose short of `size` is filled.
    function _entry(
        uint256 cash,
        uint256 held,
        uint256 size,
        bool sells,
        uint256 limit,
        bool reported
    ) internal returns (uint256) {
        Book memory e;
        e.capitalCash = cash;
        e.asset = held;
        e.shortSize = size;
        vault.setRoundBooks(e, _empty(), 0);
        usdg.mint(address(vault), cash);
        asset.mint(address(vault), held);
        return _issue(CommandKind.Entry, sells, limit, reported);
    }

    /// @dev An exit that holds `held` asset, with `size` of its short left.
    function _exit(uint256 held, uint256 size, bool reported) internal returns (uint256) {
        Book memory l;
        l.asset = held;
        l.shortSize = size;
        vault.setRoundBooks(_empty(), l, 0);
        asset.mint(address(vault), held);
        return _issue(CommandKind.Exit, true, held, reported);
    }

    /// @dev The vault holds 10 units against a short of 10, so a short needs as much asset.
    function _vaultAtOneToOne() internal {
        Book memory v;
        v.asset = 10 * unit;
        v.shortSize = 10 * unit;
        vault.setBook(v);
    }

    function _issue(CommandKind kind, bool sells, uint256 limit, bool reported)
        internal
        returns (uint256)
    {
        Command memory c;
        c.kind = kind;
        c.sellsAsset = sells;
        c.assetLimit = limit;
        c.reported = reported;
        c.issuedAt = uint64(vm.getBlockTimestamp());
        return vault.issueCommand(c);
    }

    function _empty() internal pure returns (Book memory) {}

    function _swap(address caller, uint256 id, uint256 amountIn) internal returns (uint256) {
        vm.prank(caller);
        return vault.swapForCommand(id, amountIn, 0);
    }

    /// @dev Least USDG for `amount` sold at 1.5% below Chainlink.
    function _leastUsdg(uint256 amount) internal view returns (uint256) {
        return (amount * PRICE * 9850 + 1e24 - 1) / 1e24;
    }

    // ---------------------------------------------------------------- operator

    function test_operatorSellsForTheVault() public {
        uint256 id = _vaultSale(unit);
        Book memory b = vault.book();
        b.assetToSell = unit / 2;
        vault.setBook(b);

        vm.expectEmit(false, false, false, false, address(vault));
        emit IVaultEvents.Swapped(id, true, 0, 0, 0);
        uint256 out = _swap(operator, id, unit);

        // Deep pool: within its fee and 0.01% of Chainlink.
        assertApproxEqRel(out, 1600e6, 2e14);
        assertEq(usdg.balanceOf(address(vault)), out);
        assertEq(asset.balanceOf(address(vault)), unit);
        b = vault.book();
        assertEq(b.asset, unit);
        assertEq(b.capitalCash, out);
        assertEq(b.assetToSell, 0);
        Command memory c = vault.command(id);
        assertEq(c.assetTraded, unit);
        assertEq(c.usdgTraded, out);
        // The vault pays the difference to Chainlink.
        assertEq(c.cost, int256(1600e6) - int256(out));
        assertGt(c.cost, 0);
    }

    function test_operatorBuysForAnEntry() public {
        uint256 id = _entry(10_000e6, 0, 0, false, 3 * unit, false);
        uint256 out = _swap(operator, id, 3000e6);

        assertApproxEqRel(out, 3000e6 * unit / 1600e6, 2e14);
        (Book memory e,) = _roundBooks();
        assertEq(e.asset, out);
        assertEq(e.capitalCash, 7000e6);
        Command memory c = vault.command(id);
        assertEq(c.assetTraded, out);
        assertEq(c.usdgTraded, 3000e6);
        // The entry bears its own cost.
        assertEq(c.cost, 0);
        assertEq(asset.balanceOf(address(vault)), out);
    }

    /// @dev A purchase pays more than Chainlink is worth; a reset bears its own cost.
    function test_costOfAPurchaseAndNotOfAReset() public {
        Book memory b;
        b.capitalCash = 1600e6;
        vault.setBook(b);
        usdg.mint(address(vault), 1600e6);
        uint256 reopen = _issue(CommandKind.Reopen, false, unit, false);
        uint256 out = _swap(operator, reopen, 800e6);
        assertEq(vault.command(reopen).cost, int256(800e6) - int256(out * PRICE / 1e20));
        assertGt(vault.command(reopen).cost, 0);

        uint256 reset = _issue(CommandKind.Reset, false, unit, false);
        _swap(operator, reset, 800e6);
        assertEq(vault.command(reset).cost, 0);
    }

    function test_minOutStricterThanTheTolerance() public {
        uint256 id = _vaultSale(unit);
        vm.prank(operator);
        vm.expectRevert("Too little received");
        vault.swapForCommand(id, unit, 1601e6);
        vm.prank(operator);
        vault.swapForCommand(id, unit, 1599e6);
    }

    function test_tradesWhilePaused() public {
        uint256 id = _vaultSale(unit);
        vm.prank(guardian);
        control.pause();
        _swap(operator, id, unit);
    }

    // ---------------------------------------------------------------- size

    function test_sizeAboveTheCommandFails() public {
        uint256 id = _vaultSale(unit);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, unit));
        vault.swapForCommand(id, unit + 1, 0);

        _swap(operator, id, unit * 6 / 10);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, unit * 4 / 10));
        vault.swapForCommand(id, unit / 2, 0);
        _swap(operator, id, unit * 4 / 10);
    }

    /// @dev A purchase is checked by what it bought.
    function test_purchaseAboveTheCommandFails() public {
        uint256 id = _entry(10_000e6, 0, 0, false, unit / 10, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, unit / 10));
        vault.swapForCommand(id, 1000e6, 0);
        _swap(operator, id, 150e6);
    }

    function test_purchaseAboveTheCashFails() public {
        uint256 id = _entry(1000e6, 0, 0, false, 3 * unit, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, 1000e6));
        vault.swapForCommand(id, 1000e6 + 1, 0);
    }

    function test_nothingFails() public {
        uint256 id = _vaultSale(unit);
        vm.prank(operator);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.swapForCommand(id, 0, 0);
    }

    // ---------------------------------------------------------------- price

    function test_stalePriceFails() public {
        uint256 id = _vaultSale(unit);
        uint256 updatedAt = vm.getBlockTimestamp();
        vm.warp(updatedAt + terms.maxPriceAge + 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, updatedAt));
        vault.swapForCommand(id, unit, 0);
    }

    /// @dev Pushed down 2% in this block the average still agrees with Chainlink, but the sale would
    /// get more than 1.5% less than Chainlink.
    function test_manipulatedPoolFails() public {
        uint256 id = _vaultSale(unit);
        pool.setPrice(PRICE * 9800 / 10_000);
        assertEq(vault.assetPrice(), PRICE);
        vm.prank(operator);
        vm.expectRevert("Too little received");
        vault.swapForCommand(id, unit, 0);

        // Pushed only 1%, it sells at the price of the pool.
        pool.setPrice(PRICE * 9900 / 10_000);
        uint256 out = _swap(operator, id, unit);
        assertGe(out, _leastUsdg(unit));
    }

    /// @dev Held long enough, the manipulation moves the average away from Chainlink.
    function test_poolAwayFromChainlinkFails() public {
        uint256 id = _vaultSale(unit);
        pool.setPrice(PRICE * 9800 / 10_000);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.prank(operator);
        vm.expectPartialRevert(IVaultErrors.PriceDeviates.selector);
        vault.swapForCommand(id, unit, 0);
    }

    // ---------------------------------------------------------------- anyone

    function test_anyoneElseOnlyForRounds() public {
        uint256 id = _vaultSale(unit);
        vm.prank(stranger);
        vm.expectRevert(IVaultErrors.NotOperator.selector);
        vault.swapForCommand(id, unit, 0);
    }

    function test_anyoneElseOnlyAfterTheReport() public {
        uint256 id = _entry(10_000e6, 0, 2 * unit, false, 3 * unit, false);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandNotReported.selector, id));
        vault.swapForCommand(id, 1000e6, 0);
    }

    /// @dev Short 2 at one to one needs 2: with half a unit it buys one and a half.
    function test_anyoneBuysWhatAReportedEntryNeeds() public {
        _vaultAtOneToOne();
        uint256 id = _entry(5000e6, unit / 2, 2 * unit, false, 3 * unit, true);
        uint256 out = _swap(stranger, id, 1000e6);
        uint256 left = unit * 3 / 2 - out;
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, left));
        vault.swapForCommand(id, 2000e6, 0);
        // The operator may still buy up to the limit of the command.
        _swap(operator, id, 2000e6);
    }

    /// @dev Short 1 at one to one keeps 1: of 3 it sells 2.
    function test_anyoneSellsWhatAReportedExitDoesNotKeep() public {
        _vaultAtOneToOne();
        uint256 id = _exit(3 * unit, unit, true);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, 2 * unit));
        vault.swapForCommand(id, 2 * unit + 1, 0);
        _swap(stranger, id, 2 * unit);
        (, Book memory l) = _roundBooks();
        assertEq(l.asset, unit);
    }

    /// @dev Short 2 at one to one needs 2: an entry that brought 3 sells one, however large its limit.
    function test_anyoneSellsWhatAReportedEntryDoesNotNeed() public {
        _vaultAtOneToOne();
        uint256 id = _entry(0, 3 * unit, 2 * unit, true, 2 * unit, true);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, unit));
        vault.swapForCommand(id, unit + 1, 0);
        _swap(stranger, id, unit);
    }

    /// @dev Without a short in the vault an exit keeps one unit for each unit of its short.
    function test_anyoneSellsForAnExitWhenTheVaultHasNoShort() public {
        uint256 id = _exit(3 * unit, unit, true);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, 2 * unit));
        vault.swapForCommand(id, 2 * unit + 1, 0);
        _swap(stranger, id, 2 * unit);
    }

    /// @dev Without a short left an exit sells everything.
    function test_anyoneSellsAllOfAClosedExit() public {
        _vaultAtOneToOne();
        uint256 id = _exit(3 * unit, 0, true);
        _swap(stranger, id, 3 * unit);
    }

    /// @dev An entry that got no short gives its money back as it is.
    function test_entryWithoutShortTradesNothing() public {
        _vaultAtOneToOne();
        uint256 id = _entry(5000e6, 0, 0, false, 3 * unit, true);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, 0));
        vault.swapForCommand(id, 1000e6, 0);
    }

    // ---------------------------------------------------------------- commands and status

    function test_onlyOpenCommands() public {
        uint256 id = _vaultSale(unit);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, 0));
        vault.swapForCommand(0, unit, 0);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, id + 1));
        vault.swapForCommand(id + 1, unit, 0);
        vm.stopPrank();
        vault.closeCommand(id);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.CommandUnknown.selector, id));
        vault.swapForCommand(id, unit, 0);
    }

    function test_notInAWindDown() public {
        uint256 id = _vaultSale(unit);
        vault.setBaseStatus(Status.WindDown);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.WindDown)
        );
        vault.swapForCommand(id, unit, 0);
    }

    // ---------------------------------------------------------------- pool

    /// @dev The price is read from the pool of the market, so the router must trade in it.
    function test_poolOfTheRouterIsThePoolOfTheMarket() public {
        VaultAddresses memory a = _addresses();
        vm.mockCall(
            a.poolFactory,
            abi.encodeWithSelector(IUniswapV3Factory.getPool.selector),
            abi.encode(makeAddr("another pool"))
        );
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongPool.selector, address(pool)));
        new ExtensionHarness(a, address(vault));
        vm.clearMockedCalls();

        vm.mockCall(
            a.swapRouter,
            abi.encodeWithSelector(IUniswapV3Periphery.factory.selector),
            abi.encode(makeAddr("another factory"))
        );
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongPool.selector, address(pool)));
        new ExtensionHarness(a, address(vault));
    }

    function _roundBooks() internal view returns (Book memory entry, Book memory leaving) {
        return vault.roundBooks();
    }
}
