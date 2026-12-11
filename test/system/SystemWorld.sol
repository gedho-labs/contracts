// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault, IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {
    Book,
    Command,
    EntryChoice,
    Fill,
    Report,
    ReportKind,
    Round
} from "../../src/types/GedhoTypes.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {MockToken} from "../mocks/MockToken.sol";

/// @notice Everyone outside the contracts: users, the operator with its API key, both reporters, Lighter,
/// Chainlink and the pool. It only calls what they can call on chain.
contract SystemWorld is CommonBase, StdCheats, StdUtils {
    struct Parts {
        IGedhoVault vault;
        IReportOracle oracle;
        IGedhoQueue queue;
        IGedhoSeries series;
        MockLighter lighter;
        MockOracle feed;
        MockPool pool;
        MockToken usdg;
        MockToken asset;
        MockReporter operator;
        MockReporter reporter;
        address admin;
        address timelock24;
    }

    /// @dev What the operator filled for a command at Lighter, and whether it stopped.
    struct Filled {
        uint256 size;
        uint256 notional;
        bool done;
    }

    IGedhoVault public immutable VAULT;
    IReportOracle public immutable ORACLE;
    IGedhoQueue public immutable QUEUE;
    IGedhoSeries public immutable SERIES;
    MockLighter public immutable LIGHTER;
    MockOracle public immutable FEED;
    MockPool public immutable POOL;
    MockToken public immutable USDG;
    MockToken public immutable ASSET;
    MockReporter public immutable OPERATOR;
    MockReporter public immutable REPORTER;
    address public immutable ADMIN;
    address public immutable TIMELOCK24;
    uint16 internal immutable MARKET;
    uint256 internal immutable LOT;
    uint256 internal immutable SCALE;

    /// @dev Kind of an order request at Lighter.
    uint8 internal constant CREATE_ORDER = 67;

    /// @dev Cents, as Lighter counts.
    uint32 public price;
    uint48 public account;
    mapping(uint256 commandId => Filled) public filled;
    /// @dev Requests at Lighter of the orders that the vault sent itself for a command.
    mapping(uint256 commandId => uint64[]) internal orders;
    /// @dev Percent of the short that Lighter takes in a liquidation, and how often it did.
    uint256 public liquidationShare = 100;
    uint256 public liquidations;
    /// @dev Reports read on the hour that wait, those already sent, and a held report before them.
    bytes[] internal lateOperator;
    bytes[] internal lateReporter;
    uint256 internal delivered;
    uint64 internal heldAhead;
    /// @dev Liquidated lots and their USDG at Lighter that an accepted report already had.
    uint256 internal knownLiquidatedSize;
    uint256 internal knownLiquidatedNotional;
    /// @dev Sums of `FeeCharged` and `FeeSent`.
    uint256 public feesCharged;
    uint256 public feesSent;

    constructor(Parts memory p) {
        (VAULT, ORACLE, QUEUE, SERIES) = (p.vault, p.oracle, p.queue, p.series);
        (LIGHTER, FEED, POOL, USDG, ASSET) = (p.lighter, p.feed, p.pool, p.usdg, p.asset);
        (OPERATOR, REPORTER, ADMIN, TIMELOCK24) = (p.operator, p.reporter, p.admin, p.timelock24);
        MARKET = p.vault.market().terms().lighterMarket;
        LOT = p.vault.market().shortLot();
        SCALE = p.vault.market().valueScale();
        (, int256 answer,,,) = p.feed.latestRoundData();
        price = uint32(uint256(answer) / 1e6);
    }

    // ---------------------------------------------------------------- start

    /// @notice Admin seeds the vault, the operator is added, and its first short opens.
    function start() external {
        vm.recordLogs();
        uint256 deposit = VAULT.market().terms().seedDeposit;
        USDG.mint(ADMIN, deposit);
        vm.startPrank(ADMIN);
        USDG.approve(address(VAULT), deposit);
        VAULT.seed();
        vm.stopPrank();
        LIGHTER.processAll();
        account = VAULT.lighterAccount();
        LIGHTER.useMarket(account, MARKET);
        // The operator lowers the initial margin before the first round.
        LIGHTER.setInitialMargin(account, 1000);

        bytes memory key = new bytes(40);
        key[0] = 0x01;
        vm.prank(TIMELOCK24);
        VAULT.setOperator(address(OPERATOR), 4, key);
        LIGHTER.processAll();

        nextHour(0);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        vm.prank(address(OPERATOR));
        uint256 id = VAULT.startReopen();
        buyFor(id);
        try VAULT.depositCollateral() {} catch {}
        LIGHTER.processAll();
        trade(id, type(uint256).max);
        if (!filled[id].done) stop(id);
        report();
        vm.prank(address(OPERATOR));
        VAULT.finishCommand(id);
    }

    // ---------------------------------------------------------------- time and reports

    /// @notice The next hour begins: Lighter settles `perUnit` of funding for one unit of the asset (8
    /// decimals, positive when the short receives), Chainlink answers again, and both report the hour.
    function nextHour(int256 perUnit) public returns (bool accepted) {
        vm.warp((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours);
        LIGHTER.settleFunding(MARKET, perUnit);
        FEED.push(int256(uint256(price)) * 1e6);
        return _send(ReportKind.Hourly);
    }

    /// @notice Lighter, Chainlink and the pool show a new price, in cents. The price moves by half a
    /// percent a second, and Lighter liquidates as soon as the margin is below its maintenance, so that
    /// its account never has a negative value.
    function setPrice(uint32 to) public {
        while (price != to) {
            advance(vm.getBlockTimestamp() + 1);
            uint256 next = to > price
                ? Math.min(uint256(price) * 10_050 / 10_000 + 1, to)
                : Math.max(uint256(price) * 9950 / 10_000, to);
            _showPrice(uint32(next));
            if (account == 0) continue;
            // Parts of the short until the margin is back above the maintenance.
            while (LIGHTER.liquidatable(account)) {
                uint256 lots = uint256(-LIGHTER.account(account).position);
                LIGHTER.liquidate(account, Math.max(1, lots * liquidationShare / 100), price);
                ++liquidations;
            }
        }
    }

    function _showPrice(uint32 to) private {
        price = to;
        FEED.push(int256(uint256(to)) * 1e6);
        LIGHTER.setPrice(MARKET, to);
        POOL.setPrice(uint256(to) * 1e6);
    }

    /// @notice `count` hours pass with the same funding, each one reported.
    function passHours(uint256 count, int256 perUnit) external {
        for (uint256 i; i < count; ++i) {
            require(nextHour(perUnit), "hourly report");
        }
    }

    /// @notice Both report what happened since the last report, a minute later.
    function report() public returns (bool accepted) {
        advance(vm.getBlockTimestamp() + 1 minutes);
        if (vm.getBlockTimestamp() % 1 hours == 0) vm.warp(vm.getBlockTimestamp() + 1);
        return _send(ReportKind.Execution);
    }

    /// @notice Time passes until `to`. Both report every hour on the way, without funding.
    function advance(uint256 to) public {
        while ((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours <= to) nextHour(0);
        if (vm.getBlockTimestamp() < to) vm.warp(to);
    }

    function _send(ReportKind kind) internal returns (bool accepted) {
        // Lighter executes what is queued within a minute.
        LIGHTER.processAll();
        watchOrders();
        if (delivered < lateOperator.length && !deliver()) {
            _notAccepted(kind);
            return false;
        }
        uint64 number = ORACLE.lastNumber() + 1;
        MockReporter.Distortion memory none;
        (Report memory a, Report memory b) = _readBoth(kind, number, none, false);
        OPERATOR.submit(ORACLE, a);
        REPORTER.submit(ORACLE, b);
        accepted = ORACLE.lastNumber() == number;
        if (accepted) {
            _afterRead();
            _forget();
        } else {
            _notAccepted(kind);
        }
    }

    /// @dev Both read Lighter now. One of them adds `lie` to the truth.
    function _readBoth(
        ReportKind kind,
        uint64 number,
        MockReporter.Distortion memory lie,
        bool operatorLies
    ) internal returns (Report memory a, Report memory b) {
        Fill[] memory fills = _fills();
        MockReporter.Distortion memory honest;
        honest.liquidationRoundId = _liquidationRoundShift();
        lie.liquidationRoundId += honest.liquidationRoundId;
        OPERATOR.distort(operatorLies ? lie : honest);
        REPORTER.distort(operatorLies ? honest : lie);
        a = OPERATOR.read(kind, number, fills);
        b = REPORTER.read(kind, number, fills);
        MockReporter.Distortion memory none;
        OPERATOR.distort(none);
        REPORTER.distort(none);
    }

    /// @dev What was read is taken, now or later, so a liquidation until now is not reported again.
    function _afterRead() internal {
        OPERATOR.accepted();
        REPORTER.accepted();
        if (account != 0) {
            MockLighter.Account memory l = LIGHTER.account(account);
            (knownLiquidatedSize, knownLiquidatedNotional) =
            (l.liquidatedSize, l.liquidatedNotional);
        }
    }

    /// @dev The reporters name the Chainlink round of the price of the liquidations since the last report,
    /// as they do for fills. The mock reporter names the latest round; this is how far back the right one
    /// is.
    function _liquidationRoundShift() internal view returns (int256) {
        if (account == 0) return 0;
        MockLighter.Account memory l = LIGHTER.account(account);
        uint256 size = l.liquidatedSize - knownLiquidatedSize;
        if (size == 0) return 0;
        uint256 cents = (l.liquidatedNotional - knownLiquidatedNotional) / size;
        (uint80 latest,,,,) = FEED.latestRoundData();
        uint80 best = _bestRound(cents, ORACLE.lastTime());
        return int256(uint256(best)) - int256(uint256(latest));
    }

    // ---------------------------------------------------------------- late reports

    /// @notice The next hour begins and both read it on the hour, but the reports wait.
    function silentHour(int256 perUnit) public {
        vm.warp((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours);
        LIGHTER.settleFunding(MARKET, perUnit);
        FEED.push(int256(uint256(price)) * 1e6);
        LIGHTER.processAll();
        watchOrders();
        uint64 number =
            ORACLE.lastNumber() + 1 + heldAhead + uint64(lateOperator.length - delivered);
        MockReporter.Distortion memory none;
        (Report memory a, Report memory b) = _readBoth(ReportKind.Hourly, number, none, false);
        lateOperator.push(abi.encode(a));
        lateReporter.push(abi.encode(b));
        _afterRead();
    }

    /// @notice The waiting reports arrive in order. False when one of them is not taken.
    function deliver() public returns (bool) {
        while (delivered < lateOperator.length) {
            uint64 number = ORACLE.lastNumber() + 1;
            OPERATOR.submit(ORACLE, abi.decode(lateOperator[delivered], (Report)));
            REPORTER.submit(ORACLE, abi.decode(lateReporter[delivered], (Report)));
            if (ORACLE.lastNumber() != number) return false;
            ++delivered;
            _forget();
        }
        delete lateOperator;
        delete lateReporter;
        delivered = 0;
        return true;
    }

    /// @dev Both told the truth and the oracle did not take it.
    function _notAccepted(ReportKind kind) internal virtual {}

    /// @dev Every open command issued until now that was not reported done: those of the operator with an
    /// order first, then those of the contract, each in the order of their id.
    function _fills() internal view returns (Fill[] memory fills) {
        uint256[] memory open = _sorted(VAULT.openCommands());
        fills = new Fill[](open.length);
        uint256 n;
        for (uint256 pass; pass < 2; ++pass) {
            for (uint256 i; i < open.length; ++i) {
                Command memory c = VAULT.command(open[i]);
                if (c.reported || c.issuedAt > vm.getBlockTimestamp()) continue;
                if (c.sentByContract != (pass == 1)) continue;
                if (!c.sentByContract && c.size == 0) continue;
                Filled memory f = c.sentByContract ? _contractFill(open[i]) : filled[open[i]];
                fills[n++] = Fill(open[i], f.size, f.notional, _fillRound(c, f), f.done);
            }
        }
        assembly ("memory-safe") {
            mstore(fills, n)
        }
    }

    /// @notice Orders the vault sent itself since the last look belong to its newest command of the
    /// contract. Keeps watching.
    function watchOrders() public {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.recordLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter == address(VAULT) && l.topics[0] == IVaultEvents.FeeCharged.selector) {
                (uint256 fee,,) = abi.decode(l.data, (uint256, uint256, int256));
                feesCharged += fee;
            }
            if (l.emitter == address(VAULT) && l.topics[0] == IVaultEvents.FeeSent.selector) {
                feesSent += abi.decode(l.data, (uint256));
            }
            if (
                l.emitter != address(LIGHTER)
                    || l.topics[0] != IZkLighter.NewPriorityRequest.selector
            ) {
                continue;
            }
            (address sender, uint64 serial, uint8 kind,,) =
                abi.decode(l.data, (address, uint64, uint8, bytes, uint64));
            if (sender != address(VAULT) || kind != CREATE_ORDER) continue;
            uint256 id = _newestOfTheContract();
            if (id != 0) orders[id].push(serial);
        }
    }

    function _newestOfTheContract() internal view returns (uint256 id) {
        uint256[] memory open = VAULT.openCommands();
        for (uint256 i; i < open.length; ++i) {
            Command memory c = VAULT.command(open[i]);
            if (c.sentByContract && !c.reported && open[i] > id) id = open[i];
        }
    }

    /// @dev What Lighter did with the orders of a command of the contract. Done once all ran.
    /// @dev The round of the price at which the part since the last report filled.
    function _fillRound(Command memory c, Filled memory f) internal view returns (uint80) {
        if (f.size <= c.filledSize) {
            (uint80 latest,,,,) = FEED.latestRoundData();
            return latest;
        }
        uint256 cents = Math.mulDiv(f.notional - c.filledNotional, 1e14, f.size - c.filledSize);
        return _bestRound(cents, c.issuedAt);
    }

    /// @dev Among the rounds in force since `since`, the one whose price is closest to `cents`.
    function _bestRound(uint256 cents, uint256 since) internal view returns (uint80 best) {
        (uint80 latest,,,,) = FEED.latestRoundData();
        uint256 gap = type(uint256).max;
        best = latest;
        for (uint80 id = latest; uint64(id) != 0; --id) {
            (, int256 answer,, uint256 updatedAt,) = FEED.getRoundData(id);
            uint256 at = uint256(answer) / 1e6;
            uint256 off = at > cents ? at - cents : cents - at;
            if (off < gap) (best, gap) = (id, off);
            if (updatedAt <= since) break;
        }
    }

    function _contractFill(uint256 id) internal view returns (Filled memory f) {
        uint64[] memory serials = orders[id];
        f.done = serials.length != 0;
        for (uint256 i; i < serials.length; ++i) {
            MockLighter.Result memory r = LIGHTER.result(serials[i]);
            f.size += r.size * LOT;
            f.notional += r.notional;
            f.done = f.done && r.processed;
        }
    }

    /// @dev Commands reported done are not reported again.
    function _forget() internal {
        uint256[] memory open = VAULT.openCommands();
        for (uint256 i; i < open.length; ++i) {
            if (VAULT.command(open[i]).reported) delete filled[open[i]];
        }
    }

    function _sorted(uint256[] memory ids) internal pure returns (uint256[] memory) {
        for (uint256 i = 1; i < ids.length; ++i) {
            for (uint256 j = i; j > 0 && ids[j - 1] > ids[j]; --j) {
                (ids[j - 1], ids[j]) = (ids[j], ids[j - 1]);
            }
        }
        return ids;
    }

    // ---------------------------------------------------------------- operator

    /// @notice The operator sends one market order for at most `lots` of a command, and stops.
    function trade(uint256 id, uint256 lots) public returns (uint256 size) {
        Command memory c = VAULT.command(id);
        uint256 left = (c.size - filled[id].size) / LOT;
        lots = Math.min(lots, left);
        if (lots != 0) {
            (uint256 got, uint256 notional) =
                LIGHTER.trade(account, c.opensShort, lots, c.opensShort ? 1 : type(uint32).max);
            size = got * LOT;
            filled[id].size += size;
            filled[id].notional += notional;
        }
        filled[id].done = filled[id].size >= c.size;
    }

    /// @notice A command that is not filled completely ends at its deadline.
    function stop(uint256 id) public {
        advance(VAULT.command(id).deadline);
        filled[id].done = true;
    }

    /// @notice The operator buys the asset a command may buy, at the price of the pool.
    function buyFor(uint256 id) public returns (uint256 bought) {
        Command memory c = VAULT.command(id);
        if (c.sellsAsset || c.assetLimit <= c.assetTraded) return 0;
        uint256 want = c.assetLimit - c.assetTraded;
        uint256 money = _moneyFor(want);
        vm.prank(address(OPERATOR));
        return VAULT.swapForCommand(id, money, 0);
    }

    // ---------------------------------------------------------------- users

    function requestEntry(address owner, uint256 usdgAmount, EntryChoice memory choice)
        external
        returns (uint256 id)
    {
        USDG.mint(owner, usdgAmount);
        vm.startPrank(owner);
        USDG.approve(address(QUEUE), usdgAmount);
        id = QUEUE.requestEntry(usdgAmount, 0, owner, choice);
        vm.stopPrank();
    }

    function requestExit(address owner, uint256 shares) external returns (uint256 id) {
        vm.startPrank(owner);
        VAULT.approve(address(QUEUE), shares);
        id = QUEUE.requestExit(shares, owner);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- rounds

    /// @notice A whole round at minute 10 of this hour: the operator fills `lots` of each order, both
    /// report, anyone trades the asset, Lighter pays, and the round is final.
    function round(uint256 lots) external returns (uint64 hour) {
        hour = uint64(vm.getBlockTimestamp() / 1 hours * 1 hours);
        vm.warp(hour + 10 minutes);
        QUEUE.closeRound();
        Round memory r = QUEUE.round(hour);
        try VAULT.depositCollateral() {} catch {}
        LIGHTER.processAll();
        if (r.entryCommandId != 0) trade(r.entryCommandId, lots);
        if (r.exitCommandId != 0) trade(r.exitCommandId, lots);
        if (r.entryCommandId != 0 && !filled[r.entryCommandId].done) stop(r.entryCommandId);
        if (r.exitCommandId != 0 && !filled[r.exitCommandId].done) stop(r.exitCommandId);
        require(report(), "execution report");
        if (r.entryCommandId != 0) swapAsAnyone(r.entryCommandId);
        if (r.exitCommandId != 0) swapAsAnyone(r.exitCommandId);
        QUEUE.finalizeRound();
        payFromLighter();
    }

    /// @notice Anyone trades the asset that a reported round still needs, as much as the vault allows.
    function swapAsAnyone(uint256 id) public returns (uint256 traded) {
        Command memory c = VAULT.command(id);
        if (c.finished || !c.reported) return 0;
        if (c.sellsAsset) return _trySwap(id, type(uint128).max);
        // Asks for all money first; the refusal tells how much asset may come.
        (Book memory entry,) = VAULT.roundBooks();
        uint256 room;
        try VAULT.swapForCommand(id, entry.capitalCash, 0) returns (uint256 out) {
            return out;
        } catch (bytes memory reason) {
            room = _limit(reason);
        }
        // Less than a lot is still bought, and sold below: the vault ignores such a gap when a book
        // joins, but the asset per short that the entry leaves behind can push the excess of an exit of
        // the same round over a lot, which then holds up the round.
        if (room == 0) return 0;
        return _trySwap(id, _moneyFor(room));
    }

    /// @dev USDG that buys a little less than `amount` of the asset in the pool, after its fee.
    function _moneyFor(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, POOL.price() * (1e6 + POOL.fee()), 1e26);
    }

    function _trySwap(uint256 id, uint256 amount) private returns (uint256) {
        if (amount == 0) return 0;
        try VAULT.swapForCommand(id, amount, 0) returns (uint256 out) {
            return out;
        } catch (bytes memory reason) {
            uint256 room = _limit(reason);
            if (room == 0 || room >= amount) return 0;
            // A sale worth less than a cent gets nothing back from the pool.
            if (VAULT.command(id).sellsAsset && Math.mulDiv(room, POOL.price(), 1e20) < 1e4) {
                return 0;
            }
            return VAULT.swapForCommand(id, room, 0);
        }
    }

    /// @dev The limit of an AboveLimit refusal. Zero for any refusal that says there is nothing to do
    /// now.
    function _limit(bytes memory reason) private pure returns (uint256 room) {
        bytes4 selector = bytes4(reason);
        if (selector == IVaultErrors.AboveLimit.selector) {
            assembly ("memory-safe") {
                room := mload(add(reason, 36))
            }
            return room;
        }
        // Chainlink moved away from the ten-minute average of the pool: the swap waits for the pool.
        if (selector == IVaultErrors.PriceDeviates.selector) return 0;
        require(selector == IVaultErrors.NothingToDo.selector, "swap refused");
    }

    // ---------------------------------------------------------------- Lighter pays

    /// @notice Lighter executes what is queued, and anyone moves what it paid into the vault.
    function payFromLighter() public returns (uint256 collected) {
        LIGHTER.processAll();
        LIGHTER.finishWithdrawals(address(VAULT));
        uint128 pending = uint128(LIGHTER.getPendingBalance(address(VAULT), P.LIGHTER_ASSET_USDG));
        if (pending != 0) {
            LIGHTER.withdrawPendingBalance(address(VAULT), P.LIGHTER_ASSET_USDG, pending);
        }
        return VAULT.collect();
    }
}
