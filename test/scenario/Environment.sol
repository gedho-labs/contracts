// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {
    Book,
    Command,
    CommandKind,
    Fill,
    Report,
    ReportKind,
    Status
} from "../../src/types/GedhoTypes.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {ReferenceVault} from "../reference/ReferenceVault.sol";

/// @notice Robinhood Chain with mocks at the real addresses. This contract is the vault: it owns the
/// money and the Lighter account, and tells the reference what it does.
abstract contract Environment is Test {
    uint32 internal constant START_PRICE = 162_100;
    uint256 internal constant CAPITAL = 10_000e6;
    uint256 internal constant SUPPLY = 10_000e18;
    /// @dev Liquidity without a limit.
    uint256 internal constant ALL = type(uint256).max;

    MockToken internal usdg = MockToken(RobinhoodChain.USDG);
    MockLighter internal lighter = MockLighter(RobinhoodChain.ZK_LIGHTER);
    MockSwapRouter internal router = MockSwapRouter(RobinhoodChain.UNISWAP_V3_SWAP_ROUTER);

    MarketTerms internal terms;
    GedhoMarket internal market;
    MockToken internal weth;
    MockOracle internal feed;
    MockPool internal pool;
    MockReporter internal operator;
    MockReporter internal second;
    ReferenceVault internal vault;
    uint48 internal account;
    uint64 private _orderSerial;

    function setUp() public virtual {
        vm.chainId(RobinhoodChain.CHAIN_ID);
        vm.warp(1_796_000_400); // on the hour
        terms = MarketFile.read("markets/ETH.json");
        weth = MockToken(terms.asset);
        feed = MockOracle(terms.priceFeed);
        pool = MockPool(terms.pool);
        deployCodeTo("MockToken.sol:MockToken", abi.encode("USDG", uint8(6)), address(usdg));
        deployCodeTo("MockToken.sol:MockToken", abi.encode("WETH", uint8(18)), address(weth));
        deployCodeTo("MockLighter.sol:MockLighter", abi.encode(usdg), address(lighter));
        deployCodeTo(
            "MockOracle.sol:MockOracle",
            abi.encode(int256(uint256(START_PRICE)) * 1e6),
            address(feed)
        );
        deployCodeTo(
            "MockPool.sol:MockPool",
            abi.encode(weth, usdg, uint24(100), uint256(START_PRICE) * 1e6, uint128(1e18)),
            address(pool)
        );
        deployCodeTo("MockSwapRouter.sol:MockSwapRouter", "", address(router));
        router.addPool(pool);
        usdg.mint(address(pool), 1e15);
        weth.mint(address(pool), 1e27);
        usdg.mint(address(lighter), 1e15);
        usdg.approve(address(lighter), type(uint256).max);
        usdg.approve(address(router), type(uint256).max);
        weth.approve(address(router), type(uint256).max);
        lighter.setPrice(START_PRICE);

        operator = new MockReporter(lighter, feed, address(this));
        second = new MockReporter(lighter, feed, address(this));
        market = new GedhoMarket(terms, address(usdg));
        vault = _newReference();
        _start();
    }

    function _newReference() internal returns (ReferenceVault) {
        return new ReferenceVault(market, lighter);
    }

    /// @dev Two thirds of the capital become ETH and its short, the rest is collateral.
    function _start() internal virtual {
        uint256 lots = CAPITAL * 2 / 3 / START_PRICE;
        uint256 notional = lots * START_PRICE;
        uint256 collateral = CAPITAL - notional;
        weth.mint(address(this), lots * 1e14);
        _createAccount(collateral);
        (uint256 filled,) = lighter.trade(account, true, lots, START_PRICE);
        assertEq(filled, lots);

        Book memory b;
        b.asset = lots * 1e14;
        b.collateral = int256(collateral);
        b.shortSize = lots * 1e14;
        b.shortNotional = int256(notional);
        vault.begin(b, SUPPLY);
    }

    function _createAccount(uint256 collateral) internal {
        usdg.mint(address(this), collateral);
        lighter.deposit(address(this), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, collateral);
        lighter.processAll();
        account = lighter.addressToAccountIndex(address(this));
        lighter.setInitialMargin(account, 1000);
    }

    // ---------------------------------------------------------------- prices and time

    /// @dev Chainlink, Lighter and the pool move together. The average of the pool follows later.
    function _setEth(uint32 price) internal {
        feed.push(int256(uint256(price)) * 1e6);
        pool.setPrice(uint256(price) * 1e6);
        lighter.setPrice(price);
    }

    /// @dev Lowest price in cents that is `bps` above the price at 2x.
    function _risen(uint256 bps) internal view returns (uint32) {
        uint256 price = vault.referencePrice() * (10_000 + bps);
        return uint32((price + 1e10 - 1) / 1e10);
    }

    /// @dev Chainlink gives the same price again, so that it does not become old.
    function _refresh() internal {
        (, int256 answer,,,) = feed.latestRoundData();
        feed.push(answer);
    }

    function _raiseEth(uint256 bps) internal returns (uint32 price) {
        price = _risen(bps);
        _setEth(price);
    }

    function _wait(uint256 time) internal {
        vm.warp(vm.getBlockTimestamp() + time);
    }

    /// @dev Moves to the next hour, where Lighter pays `perEth` (8 decimals) for 1 ETH of short.
    function _nextHour(int256 perEth) internal {
        vm.warp((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours);
        lighter.settleFunding(perEth);
    }

    // ---------------------------------------------------------------- reports

    function _fills() internal pure returns (Fill[] memory) {
        return new Fill[](0);
    }

    /// @dev Total result of a command, at the latest Chainlink round.
    function _fill(uint256 commandId, uint256 lots, uint256 notional, bool done)
        internal
        view
        returns (Fill[] memory fills)
    {
        (uint80 round,,,,) = feed.latestRoundData();
        fills = new Fill[](1);
        fills[0] = Fill(commandId, lots * 1e14, notional, round, done);
    }

    function _read(ReportKind kind, Fill[] memory fills)
        internal
        view
        returns (Report memory a, Report memory b)
    {
        uint64 number = vault.lastNumber() + 1;
        (a, b) = (operator.read(kind, number, fills), second.read(kind, number, fills));
    }

    function _report(ReportKind kind, Fill[] memory fills)
        internal
        returns (ReferenceVault.Outcome outcome)
    {
        (Report memory a, Report memory b) = _read(kind, fills);
        outcome = vault.receiveReports(a, b);
        if (outcome == ReferenceVault.Outcome.Accepted) {
            operator.accepted();
            second.accepted();
        }
    }

    function _accept(ReportKind kind, Fill[] memory fills) internal {
        assertEq(uint8(_report(kind, fills)), uint8(ReferenceVault.Outcome.Accepted), "accepted");
        _checkMoney();
    }

    function _hour(int256 perEth) internal {
        _nextHour(perEth);
        _accept(ReportKind.Hourly, _fills());
    }

    /// @dev The money is where the books say.
    function _checkMoney() internal view {
        Book memory b = vault.book();
        assertEq(weth.balanceOf(address(this)), b.asset, "ETH");
        assertEq(usdg.balanceOf(address(this)), b.capitalCash + b.boxCash, "USDG");
        assertEq(uint256(-lighter.account(account).position) * 1e14, b.shortSize, "short");
    }

    /// @dev Cash of the books and at Lighter. Only equal when nothing is on its way.
    function _checkCash() internal view {
        Book memory b = vault.book();
        assertEq(
            lighter.account(account).cash,
            b.collateral + b.shortNotional + b.adjustment + b.boxReceivable,
            "cash"
        );
    }

    /// @dev Reports an order as final, a minute later, and closes the command.
    function _finish(uint256 id, uint256 lots, uint256 notional) internal {
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fill(id, lots, notional, true));
        vault.finishCommand(id, false);
    }

    // ---------------------------------------------------------------- reports that come late

    Report[2][] private _late;
    uint256 private _delivered;

    /// @dev The reporters read the next hour but send nothing yet.
    function _silentHour() internal {
        _silentHour(0, _fills());
    }

    function _silentHour(int256 perEth, Fill[] memory fills) internal {
        _nextHour(perEth);
        uint64 number = vault.lastNumber() + 1 + uint64(_late.length - _delivered);
        _late.push();
        Report[2] storage pair = _late[_late.length - 1];
        _store(pair[0], operator.read(ReportKind.Hourly, number, fills));
        _store(pair[1], second.read(ReportKind.Hourly, number, fills));
        operator.accepted();
        second.accepted();
    }

    /// @dev Sends the oldest reports until one is held.
    /// @return outcome Of the last one.
    function _deliver() internal returns (ReferenceVault.Outcome outcome) {
        while (_delivered < _late.length) {
            outcome = vault.receiveReports(_late[_delivered][0], _late[_delivered][1]);
            if (outcome != ReferenceVault.Outcome.Accepted) return outcome;
            ++_delivered;
        }
    }

    function _deliverOne() internal returns (ReferenceVault.Outcome outcome) {
        outcome = vault.receiveReports(_late[_delivered][0], _late[_delivered][1]);
        if (outcome == ReferenceVault.Outcome.Accepted) ++_delivered;
    }

    /// @dev The held report was approved and waited long enough.
    function _executeHeld() internal {
        vault.executeExceptional(_late[_delivered++][0]);
    }

    function _catchUp() internal {
        assertEq(uint8(_deliver()), uint8(ReferenceVault.Outcome.Accepted), "late report");
    }

    function _store(Report storage to, Report memory from) private {
        to.kind = from.kind;
        to.number = from.number;
        to.time = from.time;
        to.funding = from.funding;
        to.shortSize = from.shortSize;
        to.cash = from.cash;
        to.depositsCredited = from.depositsCredited;
        to.withdrawalsExecuted = from.withdrawalsExecuted;
        to.liquidated = from.liquidated;
        to.liquidatedSize = from.liquidatedSize;
        to.liquidatedNotional = from.liquidatedNotional;
        to.liquidationRoundId = from.liquidationRoundId;
        for (uint256 i; i < from.fills.length; ++i) {
            to.fills.push(from.fills[i]);
        }
    }

    // ---------------------------------------------------------------- what the vault does

    function _swap(MockToken from, MockToken to, uint256 amount, uint256 least)
        private
        returns (uint256)
    {
        return router.exactInputSingle(
            MockSwapRouter.ExactInputSingleParams(
                address(from), address(to), pool.fee(), address(this), amount, least, 0
            )
        );
    }

    /// @dev Sells ETH for a command.
    function _sell(uint256 id, uint256 eth) internal {
        vault.swapped(id, true, eth, _swap(weth, usdg, eth, vault.leastUsdg(eth)));
    }

    /// @dev Buys what a command may buy, as much as its value at the price of the pool pays.
    function _buy(uint256 id) internal {
        Command memory c = vault.command(id);
        uint256 left = c.assetLimit - c.assetTraded;
        uint256 money = left * pool.price() / 1e20;
        uint256 eth = _swap(usdg, weth, money, vault.leastEth(money));
        assertLe(eth, left);
        vault.swapped(id, false, eth, money);
    }

    /// @dev Anyone sells ETH that lost its short.
    function _sellFree(uint256 eth) internal {
        vault.soldAfterTrigger(eth, _swap(weth, usdg, eth, vault.leastUsdg(eth)));
    }

    function _depositCollateral() internal {
        uint256 amount = vault.depositedCollateral();
        if (amount == 0) return;
        lighter.deposit(address(this), P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, amount);
    }

    /// @dev Money asked from Lighter arrives.
    function _withdraw(uint256 amount) internal {
        uint256 before = lighter.withdrawalsExecuted(address(this));
        lighter.withdraw(account, P.LIGHTER_ASSET_USDG, P.LIGHTER_ROUTE_PERPS, uint64(amount));
        lighter.processAll();
        assertEq(lighter.withdrawalsExecuted(address(this)) - before, amount, "withdrawal");
        lighter.finishWithdrawals(address(this));
        lighter.withdrawPendingBalance(address(this), P.LIGHTER_ASSET_USDG, uint128(amount));
    }

    /// @dev The market order of the operator for a command. At most `fillable` lots are there.
    function _trade(uint256 id, uint256 fillable)
        internal
        returns (uint256 lots, uint256 notional)
    {
        Command memory c = vault.command(id);
        lighter.setLiquidity(fillable);
        (lots, notional) = lighter.trade(
            account, c.opensShort, c.size / 1e14, c.opensShort ? 1 : type(uint32).max
        );
        lighter.setLiquidity(type(uint256).max);
    }

    /// @dev Closing order of a command of the contract. It only waits in the queue of Lighter.
    function _send(uint256 id) internal {
        Command memory c = vault.command(id);
        bool whole = c.kind == CommandKind.EmergencyExit || c.kind == CommandKind.AdminClose;
        lighter.cancelAllOrders(account);
        _orderSerial = lighter.executedPriorityRequestCount() + lighter.openPriorityRequestCount();
        lighter.createOrder(account, 0, whole ? 0 : uint48(c.size / 1e14), _worstPrice(), 0, 1);
    }

    /// @dev In cents, rounded up like the price step of Lighter.
    function _worstPrice() internal view returns (uint32) {
        return uint32((vault.worstOrderPrice() + 1e6 - 1) / 1e6);
    }

    /// @dev What Lighter did with the last closing order of the contract.
    function _lastOrder() internal view returns (MockLighter.Result memory) {
        return lighter.result(_orderSerial);
    }

    /// @dev Lighter processes the order of the contract, and both reporters say how it ended.
    function _finishContractOrder(uint256 id) internal returns (uint256 filled) {
        lighter.processAll();
        filled = _lastOrder().size;
        _finish(id, filled, _lastOrder().notional);
    }

    function _assertStatus(Status expected) internal view {
        assertEq(uint8(vault.status()), uint8(expected), "status");
    }

    function _assertHeld(uint256 reason) internal view {
        _assertStatus(Status.Held);
        assertEq(vault.holdReasons(), reason, "hold");
    }

    function _assertBase(Status expected) internal view {
        assertEq(uint8(vault.baseStatus()), uint8(expected), "base status");
    }

    /// @dev The next call must be refused.
    function _refused() internal {
        vm.expectRevert(ReferenceVault.NotAllowed.selector);
    }

    // ---------------------------------------------------------------- views

    function _round() internal view returns (uint80 id) {
        (id,,,,) = feed.latestRoundData();
    }

    /// @dev Short at Lighter.
    function _position() internal view returns (uint256) {
        return uint256(-lighter.account(account).position) * 1e14;
    }

    function _eth() internal view returns (uint256) {
        return vault.book().asset;
    }

    function _honest() internal pure returns (MockReporter.Distortion memory) {}

    // ---------------------------------------------------------------- situations

    /// @dev No reports for more than two hours.
    function _silence() internal {
        _silentHour();
        _silentHour();
        _wait(1);
    }

    /// @dev Adjustment in progress. ETH rose by 24%.
    function _adjustment() internal returns (uint256 id, uint256 size) {
        _raiseEth(terms.adjustRiseBps);
        _wait(10 minutes);
        id = vault.startAdjustment();
        size = vault.command(id).size;
    }

    /// @dev Both reporters say that Lighter closed the whole short after a jump.
    function _loseShort() internal {
        uint32 price = _raiseEth(5000);
        lighter.liquidate(account, _position() / 1e14, price);
        _wait(10 minutes);
        _accept(ReportKind.Execution, _fills());
        _assertStatus(Status.NoShort);
    }

    // ---------------------------------------------------------------- differences

    /// @dev Lighter takes `lots` of the short, so `lots` of ETH are too much.
    function _tooMuchEth(uint256 lots) internal {
        lighter.deleverage(account, lots, lighter.markPrice());
        _wait(1 minutes);
        _accept(ReportKind.Execution, _fills());
    }

    /// @dev An adjustment sold its ETH but closed nothing.
    function _tooMuchShort() internal returns (uint256 size) {
        uint256 id;
        (id, size) = _adjustment();
        _sell(id, size);
        _wait(P.COMMAND_LIFETIME);
        _finish(id, 0, 0);
    }

    // ---------------------------------------------------------------- exceptional reports

    /// @dev Both reporters send the same report, and it is held for `bits`.
    function _hold(ReportKind kind, Fill[] memory fills, uint256 bits) internal {
        _late.push();
        Report[2] storage pair = _late[_late.length - 1];
        (Report memory a, Report memory b) = _read(kind, fills);
        assertEq(vault.limitsBroken(a), bits, "limits");
        _store(pair[0], a);
        _store(pair[1], b);
        operator.accepted();
        second.accepted();
        assertEq(uint8(_deliver()), uint8(ReferenceVault.Outcome.Limit), "held");
    }

    /// @dev Admin approves the held report. The hours of the waiting time are read and follow in order.
    function _approveHeld() internal {
        vault.approveExceptional(0);
        _refresh();
        while (vm.getBlockTimestamp() < vault.exceptionalReadyAt()) {
            _silentHour();
        }
        _refresh();
        _executeHeld();
        _checkMoney();
        _checkCash();
        _catchUp();
    }
}
