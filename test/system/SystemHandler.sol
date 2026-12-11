// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {
    Command,
    CommandKind,
    EntryChoice,
    Report,
    ReportKind,
    Series,
    Status
} from "../../src/types/GedhoTypes.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {SystemWorld} from "./SystemWorld.sol";

/// @notice Random life of a market through the deployed contracts. Every refusal a contract chooses is
/// allowed; a panic, a failed transfer, an overflow or a refusal of the world is counted as a failure.
contract SystemHandler is SystemWorld {
    address[] public users;
    uint256[] public entries;
    uint256[] public exits;

    mapping(bytes32 action => uint256) public done;
    /// @dev Failures that no rule explains, and the last one.
    uint256 public failures;
    bytes public lastFailure;
    bytes32 public lastFailedAction;
    /// @dev Rounding that gave a user more than the exact amount, and the last action.
    uint256 public roundingGains;
    bytes32 public lastRoundingGain;
    /// @dev Falls of the peak of the fee, and the highest peak seen.
    uint256 public peakDrops;
    int256 public highestPeak;
    /// @dev Share prices that fell where no rule lets them.
    uint256 public priceDrops;
    bytes32 public lastDrop;
    /// @dev The last refusal of each action, to see what the random order runs into.
    mapping(bytes32 action => bytes4) public lastRefusal;

    constructor(Parts memory p, address[] memory users_) SystemWorld(p) {
        users = users_;
    }

    /// @dev Events are read after every step, so that the sums are complete between steps.
    modifier counted(bytes32 action) {
        ++done[action];
        watchOrders();
        _;
        watchOrders();
        _watchPeak(action);
    }

    function userCount() external view returns (uint256) {
        return users.length;
    }

    function entryCount() external view returns (uint256) {
        return entries.length;
    }

    function exitCount() external view returns (uint256) {
        return exits.length;
    }

    // ---------------------------------------------------------------- market

    /// @notice The next hour: the price moves up to 3% and funding stays within the limits of an hour.
    function hour(int256 funding, int256 moveBps) external counted("hour") {
        moveBps = bound(moveBps, -300, 300);
        uint32 to = uint32(uint256(int256(uint256(price)) * (10_000 + moveBps) / 10_000));
        setPrice(uint32(bound(to, 100_000, 1_000_000)));
        int256 most = int256(uint256(price)) * 15;
        if (nextHour(bound(funding, -most, most))) ++done["hour reported"];
    }

    /// @notice Up to two days pass, with the same funding every hour.
    function wait(uint256 count, int256 funding) external counted("wait") {
        int256 most = int256(uint256(price)) * 15;
        funding = bound(funding, -most, most);
        count = bound(count, 1, 48);
        for (uint256 i; i < count; ++i) {
            if (!nextHour(funding)) return;
            ++done["hour reported"];
        }
    }

    // ---------------------------------------------------------------- users

    function enter(uint256 who, uint256 amount) external counted("enter") {
        address owner = _user(who);
        amount = bound(amount, 50e6, 20_000e6);
        EntryChoice memory choice;
        USDG.mint(owner, amount);
        vm.startPrank(owner);
        USDG.approve(address(QUEUE), amount);
        try QUEUE.requestEntry(amount, 0, owner, choice) returns (uint256 id) {
            entries.push(id);
            ++done["entry requested"];
        } catch (bytes memory reason) {
            _refused("enter", reason);
        }
        vm.stopPrank();
    }

    function leave(uint256 who, uint256 share) external counted("leave") {
        address owner = _user(who);
        uint256 shares = VAULT.balanceOf(owner) * bound(share, 1, 100) / 100;
        if (shares == 0) return;
        vm.startPrank(owner);
        VAULT.approve(address(QUEUE), shares);
        try QUEUE.requestExit(shares, owner) returns (uint256 id) {
            exits.push(id);
            ++done["exit requested"];
        } catch (bytes memory reason) {
            _refused("leave", reason);
        }
        vm.stopPrank();
    }

    function cancel(uint256 seed, bool entry) external counted("cancel") {
        uint256[] storage ids = entry ? entries : exits;
        if (ids.length == 0) return;
        uint256 id = ids[seed % ids.length];
        address owner = entry ? QUEUE.entryRequest(id).owner : QUEUE.exitRequest(id).owner;
        vm.prank(owner);
        if (entry) {
            try QUEUE.cancelEntry(id) {
                ++done["cancelled"];
            } catch (bytes memory reason) {
                _refused("cancel", reason);
            }
        } else {
            try QUEUE.cancelExit(id) {
                ++done["cancelled"];
            } catch (bytes memory reason) {
                _refused("cancel", reason);
            }
        }
    }

    /// @notice Anyone claims every request that has something to pay.
    function claimAll() external counted("claim") {
        for (uint256 i; i < entries.length; ++i) {
            try QUEUE.claimEntry(entries[i]) {
                ++done["entry claimed"];
            } catch (bytes memory reason) {
                _refused("claim entry", reason);
            }
        }
        for (uint256 i; i < exits.length; ++i) {
            try QUEUE.claimExit(exits[i]) {
                ++done["exit claimed"];
            } catch (bytes memory reason) {
                _refused("claim exit", reason);
            }
        }
    }

    // ---------------------------------------------------------------- rounds

    /// @notice A round at minute 10, when one can close. The operator fills `share` percent of each order.
    function runRound(uint256 share) external counted("round") {
        uint256 time = vm.getBlockTimestamp();
        if (time % 1 hours > 20 minutes || ORACLE.lastHour() != time / 1 hours * 1 hours) return;
        uint256 before = VAULT.sharePrice();
        uint64 at = uint64(time / 1 hours * 1 hours);
        if (time < at + 10 minutes) vm.warp(at + 10 minutes);
        try QUEUE.closeRound() {
            ++done["round closed"];
        } catch (bytes memory reason) {
            _refused("close round", reason);
            return;
        }
        _serveRound(at, bound(share, 0, 100));
        _noDrop("round", before);
    }

    function _serveRound(uint64 at, uint256 share) private {
        uint256 entry = QUEUE.round(at).entryCommandId;
        uint256 exit = QUEUE.round(at).exitCommandId;
        try VAULT.depositCollateral() {} catch {}
        LIGHTER.processAll();
        if (entry != 0) _tradeShare(entry, share);
        if (exit != 0) _tradeShare(exit, share);
        if (entry != 0 && !filled[entry].done) stop(entry);
        if (exit != 0 && !filled[exit].done) stop(exit);
        if (!report()) return;
        if (entry != 0) swapAsAnyone(entry);
        if (exit != 0) swapAsAnyone(exit);
        Status allowed = VAULT.status();
        try QUEUE.finalizeRound() {
            ++done["round final"];
        } catch (bytes memory reason) {
            _finalizeRefused(allowed, reason);
        }
        payFromLighter();
    }

    /// @notice The round that waits is finished later, as anyone can.
    function finishRound() external counted("finish round") {
        if (QUEUE.openRound() == 0) return;
        uint256 before = VAULT.sharePrice();
        uint64 at = QUEUE.openRound();
        uint256 entry = QUEUE.round(at).entryCommandId;
        uint256 exit = QUEUE.round(at).exitCommandId;
        if (entry != 0) swapAsAnyone(entry);
        if (exit != 0) swapAsAnyone(exit);
        Status allowed = VAULT.status();
        try QUEUE.finalizeRound() {
            ++done["late round final"];
        } catch (bytes memory reason) {
            _finalizeRefused(allowed, reason);
        }
        _noDrop("late round", before);
    }

    function _tradeShare(uint256 id, uint256 share) private {
        Command memory c = VAULT.command(id);
        trade(id, Math.mulDiv(c.size / LOT, share, 100, Math.Rounding.Ceil));
    }

    // ---------------------------------------------------------------- the vault

    /// @notice Anyone moves money between the vault and Lighter, and sends the fee.
    function money(uint8 which) external counted("money") {
        which %= 4;
        if (which == 0) {
            try VAULT.depositCollateral() {}
            catch (bytes memory reason) {
                _refused("deposit", reason);
            }
        } else if (which == 1) {
            try VAULT.sweepFunding() {}
            catch (bytes memory reason) {
                _refused("sweep", reason);
            }
        } else if (which == 2) {
            payFromLighter();
        } else {
            try VAULT.sendFee() {}
            catch (bytes memory reason) {
                _refused("fee", reason);
            }
        }
    }

    /// @notice The operator or anyone starts an adjustment or an alignment, and the operator serves it.
    function position(uint8 which, uint256 share) external counted("position") {
        bool ok;
        which %= 5;
        if (which == 4) {
            // After the short was lost the operator opens it again. Half an hour later anyone first
            // sells the asset the vault still holds.
            uint256 lost = VAULT.lostShortAt();
            if (lost != 0 && VAULT.book().asset >= LOT && share % 2 == 0) {
                advance(lost + P.REOPEN_WINDOW);
                try VAULT.sellAfterTrigger(type(uint256).max, 0) {
                    ++done["sold after trigger"];
                } catch (bytes memory reason) {
                    _refused("sell after trigger", reason);
                }
                report();
            }
            try VAULT.depositCollateral() {} catch {}
            LIGHTER.processAll();
        }
        if (which == 3) {
            vm.prank(address(OPERATOR));
            try VAULT.prepareReset() {}
            catch (bytes memory reason) {
                _refused("prepare reset", reason);
            }
            payFromLighter();
        }
        vm.prank(address(OPERATOR));
        if (which == 3) {
            try VAULT.startReset() {
                ok = true;
            } catch (bytes memory reason) {
                _refused("reset", reason);
            }
        } else if (which == 0) {
            try VAULT.startAdjustment() {
                ok = true;
            } catch (bytes memory reason) {
                _refused("adjust", reason);
            }
        } else if (which == 1) {
            try VAULT.startAlign() {
                ok = true;
            } catch (bytes memory reason) {
                _refused("align", reason);
            }
        } else if (which == 4) {
            try VAULT.startReopen() {
                ok = true;
            } catch (bytes memory reason) {
                _refused("reopen", reason);
            }
        } else {
            try VAULT.publicAlign() {
                ok = true;
            } catch (bytes memory reason) {
                _refused("public align", reason);
            }
        }
        if (ok) ++done["position started"];
        serveCommands(bound(share, 0, 100));
    }

    /// @notice The operator fills the open commands of the vault, both report, the operator trades the
    /// asset, and the commands are finished.
    function serveCommands(uint256 share) public counted("serve") {
        uint256[] memory open = VAULT.openCommands();
        bool any;
        for (uint256 i; i < open.length; ++i) {
            Command memory c = VAULT.command(open[i]);
            if (_round(c.kind) || c.sentByContract || c.reported) continue;
            if (c.size != 0) _tradeShare(open[i], share);
            if (!filled[open[i]].done) stop(open[i]);
            any = true;
        }
        if (!any || !report()) return;
        open = VAULT.openCommands();
        for (uint256 i; i < open.length; ++i) {
            Command memory c = VAULT.command(open[i]);
            if (_round(c.kind)) continue;
            _operatorSwap(open[i], c);
            vm.prank(address(OPERATOR));
            try VAULT.finishCommand(open[i]) {
                ++done["command finished"];
            } catch (bytes memory reason) {
                _refused("finish", reason);
            }
        }
    }

    function _operatorSwap(uint256 id, Command memory c) private {
        if (c.sentByContract || c.assetLimit < c.assetTraded + LOT) return;
        uint256 amount = c.assetLimit - c.assetTraded;
        if (c.sellsAsset) amount = Math.min(amount, VAULT.book().asset);
        // Below a lot is dust that no operator trades. A sale spends asset, a purchase spends USDG.
        if (amount < LOT) return;
        if (!c.sellsAsset) amount = _moneyFor(amount);
        vm.prank(address(OPERATOR));
        try VAULT.swapForCommand(id, amount, 0) {
            ++done["operator swap"];
        } catch (bytes memory reason) {
            _refused("operator swap", reason);
        }
    }

    function _round(CommandKind kind) private pure returns (bool) {
        return kind == CommandKind.Entry || kind == CommandKind.Exit;
    }

    // ---------------------------------------------------------------- protections

    /// @notice The price jumps, Lighter liquidates what it may take on the way, and anyone answers: a
    /// guard after half an hour of the rise, the sale a protection still needs, a new closing order, or a
    /// look at the margin.
    function spike(uint256 bps, uint8 what, uint256 lots) external counted("spike") {
        bps = bound(bps, 500, 6000);
        what %= 5;
        liquidationShare = bound(lots, 1, 100);
        setPrice(uint32(Math.min(uint256(price) * (10_000 + bps) / 10_000, 1_000_000)));
        (uint80 risen,,,,) = FEED.latestRoundData();
        if (what == 0) {
            advance(vm.getBlockTimestamp() + P.GUARD_SUSTAINED + 1);
            try VAULT.guard(risen) {
                ++done["guard"];
            } catch (bytes memory reason) {
                _refused("guard", reason);
            }
        } else if (what == 1) {
            try VAULT.sellAfterTrigger(type(uint256).max, 0) {
                ++done["sold after trigger"];
            } catch (bytes memory reason) {
                _refused("sell after trigger", reason);
            }
        } else if (what == 3) {
            // Lighter takes part of the short to pay for the loss of somebody else. A short the rise
            // already liquidated has nothing left to take, but the liquidation is still reported.
            int256 position = LIGHTER.account(account).position;
            if (position != 0) {
                LIGHTER.deleverage(account, bound(lots, 1, uint256(-position)), price);
                ++done["deleveraged"];
            }
        } else if (what == 2) {
            try VAULT.repeatClose() {
                ++done["closed again"];
            } catch (bytes memory reason) {
                _refused("repeat close", reason);
            }
        } else {
            try VAULT.poke() {}
            catch (bytes memory reason) {
                _refused("poke", reason);
            }
        }
        // Lighter executes the orders of the contract, and both report.
        report();
    }

    // ---------------------------------------------------------------- reports

    /// @notice Reports of up to four hours arrive late, some minutes into the last one. Meanwhile anyone
    /// tries the emergency exit, a round, or a look at the margin. Then all of them arrive.
    function late(uint256 count, uint256 waited, uint8 what) external counted("late") {
        if (VAULT.openCommands().length != 0 || QUEUE.openRound() != 0) return;
        count = bound(count, 1, 4);
        for (uint256 i; i < count; ++i) {
            silentHour(0);
        }
        uint256 last = (vm.getBlockTimestamp() / 1 hours + 1) * 1 hours - 1;
        vm.warp(Math.min(vm.getBlockTimestamp() + bound(waited, 1, 59) * 1 minutes, last));
        what %= 3;
        if (what == 0) {
            try VAULT.emergencyExit() {
                ++done["emergency exit"];
            } catch (bytes memory reason) {
                _refused("emergency exit", reason);
            }
        } else if (what == 1) {
            // A round needs the report of its hour.
            try QUEUE.closeRound() {
                ++failures;
                lastFailedAction = "round without its report";
            } catch (bytes memory reason) {
                _refused("close round", reason);
            }
        } else {
            try VAULT.poke() {}
            catch (bytes memory reason) {
                _refused("poke", reason);
            }
        }
        if (!deliver()) {
            ++failures;
            lastFailure = abi.encode(VAULT.holdReasons());
            lastFailedAction = "late reports";
            return;
        }
        ++done["caught up"];
        report();
    }

    /// @notice One reporter adds something to one value. The oracle refuses the form, keeps the
    /// reports apart, or takes a difference it tolerates; then the liar sends the truth.
    function wrongReport(bool operatorLies, uint8 field, int256 amount) external counted("wrong") {
        amount = bound(amount, -1e12, 1e12);
        if (amount == 0) amount = 1;
        MockReporter.Distortion memory lie;
        field %= 6;
        if (field == 0) lie.cash = amount;
        else if (field == 1) lie.shortSize = amount * int256(LOT);
        else if (field == 2) lie.depositsCredited = amount;
        else if (field == 3) lie.withdrawalsExecuted = amount;
        else if (field == 4) lie.fillNotional = amount;
        else lie.flipLiquidated = true;
        advance(vm.getBlockTimestamp() + 1 minutes);
        if (vm.getBlockTimestamp() % 1 hours == 0) vm.warp(vm.getBlockTimestamp() + 1);
        LIGHTER.processAll();
        watchOrders();
        uint64 number = ORACLE.lastNumber() + 1;
        (Report memory a, Report memory b) =
            _readBoth(ReportKind.Execution, number, lie, operatorLies);
        try OPERATOR.submit(ORACLE, a) {}
        catch (bytes memory reason) {
            _refused("wrong report", reason);
        }
        try REPORTER.submit(ORACLE, b) {}
        catch (bytes memory reason) {
            _refused("wrong report", reason);
        }
        if (ORACLE.lastNumber() == number) {
            ++done["difference tolerated"];
            _afterRead();
            _forget();
            return;
        }
        ++done["wrong report stopped"];
        report();
    }

    /// @notice An hour of funding above its limit: the matching reports are held, Admin approves them,
    /// the hours of the waiting time are read and wait, then anyone applies the held report and the
    /// others follow.
    function exceptional() external counted("exceptional") {
        if (VAULT.openCommands().length != 0 || delivered < lateOperator.length) return;
        vm.warp((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours);
        LIGHTER.settleFunding(MARKET, int256(uint256(price)) * 300);
        FEED.push(int256(uint256(price)) * 1e6);
        LIGHTER.processAll();
        watchOrders();
        uint64 number = ORACLE.lastNumber() + 1;
        MockReporter.Distortion memory none;
        (Report memory a, Report memory b) = _readBoth(ReportKind.Hourly, number, none, false);
        OPERATOR.submit(ORACLE, a);
        REPORTER.submit(ORACLE, b);
        _afterRead();
        if (ORACLE.lastNumber() == number) {
            _forget();
            return;
        }
        ++done["report held"];
        vm.prank(ADMIN);
        try ORACLE.approveExceptional(keccak256(abi.encode(a)), 0) {}
        catch (bytes memory reason) {
            ++failures;
            lastFailure = reason;
            lastFailedAction = "approve held report";
            return;
        }
        heldAhead = 1;
        uint256 ready = vm.getBlockTimestamp() + P.EXCEPTIONAL_REPORT_DELAY;
        while (vm.getBlockTimestamp() < ready) {
            silentHour(0);
        }
        vm.warp(ready);
        heldAhead = 0;
        try ORACLE.executeExceptional(a) {
            ++done["held report applied"];
        } catch (bytes memory reason) {
            ++failures;
            lastFailure = reason;
            lastFailedAction = "apply held report";
            return;
        }
        _forget();
        if (!deliver()) {
            ++failures;
            lastFailure = abi.encode(VAULT.holdReasons());
            lastFailedAction = "late reports";
        }
    }

    // ---------------------------------------------------------------- the code of the vault

    address[2] internal code;
    mapping(uint256 part => bytes4[]) internal selectorsOf;

    /// @notice The two contracts of code that the vault runs, and their functions.
    function aim(address[2] calldata code_, bytes4[] calldata first, bytes4[] calldata second)
        external
    {
        code = code_;
        selectorsOf[0] = first;
        selectorsOf[1] = second;
    }

    /// @notice Anyone, also a role or the vault itself, calls the code of the vault directly. It must
    /// refuse every time.
    function direct(uint256 seed, uint8 who) external counted("direct") {
        uint256 part = seed % 2;
        bytes4[] storage list = selectorsOf[part];
        if (list.length == 0) return;
        bytes4 selector = list[seed / 2 % list.length];
        address[5] memory senders =
            [_user(seed), address(OPERATOR), ADMIN, TIMELOCK24, address(VAULT)];
        vm.prank(senders[who % senders.length]);
        (bool ok, bytes memory result) = code[part].call(abi.encodePacked(selector, new bytes(512)));
        if (
            ok
                || keccak256(result)
                    != keccak256(abi.encodeWithSelector(IVaultErrors.NotVault.selector))
        ) {
            ++failures;
            lastFailure = abi.encode(selector);
            lastFailedAction = "direct call";
            return;
        }
        ++done["direct refused"];
    }

    // ---------------------------------------------------------------- series

    /// @notice Opens the next series, or settles the one that ended.
    function series(uint8 which) external counted("series") {
        uint256 id = SERIES.currentSeries();
        if (which % 2 == 0 || (id != 0 && !SERIES.seriesInfo(id).settled)) {
            (int256 nav, uint256 supply, uint256 fees) =
                (VAULT.nav(), VAULT.effectiveSupply(), _fees());
            try SERIES.settle() {
                ++done["settled"];
                // The protocol fee leaves the value first; the burn keeps the price of what is left.
                int256 left = nav - int256(_fees() - fees);
                if (left > 0) _noDrop("settlement", uint256(left) * 1e30 / supply);
            } catch (bytes memory reason) {
                _refused("settle", reason);
            }
            return;
        }
        try SERIES.openSeries() {
            ++done["series opened"];
        } catch (bytes memory reason) {
            _refused("open series", reason);
        }
    }

    function split(uint256 who, uint256 packs) external counted("split") {
        address owner = _user(who);
        uint256 id = SERIES.currentSeries();
        if (id == 0) return;
        Series memory s = SERIES.seriesInfo(id);
        uint256 most = VAULT.balanceOf(owner) * 1e18 / s.sharesPerPack;
        if (most < 2) return;
        uint256 before = VAULT.balanceOf(owner);
        uint256 amount = _amount(packs, most - 1);
        vm.startPrank(owner);
        VAULT.approve(address(SERIES), type(uint256).max);
        try SERIES.split(amount, owner) returns (uint256 locked) {
            ++done["split done"];
            // The locked FV is rounded up.
            uint256 least = Math.mulDiv(s.sharesPerPack, amount, 1e18, Math.Rounding.Ceil);
            if (before - VAULT.balanceOf(owner) != locked || locked < least) _gain("split");
        } catch (bytes memory reason) {
            _refused("split", reason);
        }
        vm.stopPrank();
    }

    function merge(uint256 who, uint256 packs) external counted("merge") {
        address owner = _user(who);
        uint256 id = SERIES.currentSeries();
        if (id == 0) return;
        Series memory s = SERIES.seriesInfo(id);
        uint256 most = Math.min(IERC20(s.fix).balanceOf(owner), IERC20(s.yield).balanceOf(owner));
        if (most == 0) return;
        uint256 amount = _amount(packs, most);
        uint256 before = VAULT.balanceOf(owner);
        vm.prank(owner);
        try SERIES.merge(amount, owner) returns (uint256 returned) {
            ++done["merge done"];
            // The returned FV is rounded down.
            uint256 exact = Math.mulDiv(s.sharesPerPack, amount, 1e18);
            if (VAULT.balanceOf(owner) - before != returned || returned > exact) _gain("merge");
        } catch (bytes memory reason) {
            _refused("merge", reason);
        }
    }

    /// @notice Owners redeem Yield and Fix of every settled series they hold.
    function redeem(uint256 who) external counted("redeem") {
        address owner = _user(who);
        for (uint256 id = SERIES.currentSeries(); id > 0; --id) {
            Series memory s = SERIES.seriesInfo(id);
            if (!s.settled) continue;
            uint256 y = IERC20(s.yield).balanceOf(owner);
            uint256 f = IERC20(s.fix).balanceOf(owner);
            uint256 cash = USDG.balanceOf(owner);
            uint256 shares = VAULT.balanceOf(owner);
            vm.startPrank(owner);
            if (y != 0) {
                try SERIES.redeemYield(id, y, owner) {
                    ++done["Yield redeemed"];
                    // Never more than its exact part of the USDG of all Yield.
                    if ((USDG.balanceOf(owner) - cash) * s.packsAtSettlement > s.yieldUsdg * y) {
                        _gain("redeem Yield");
                    }
                } catch (bytes memory reason) {
                    _refused("redeem Yield", reason);
                }
            }
            if (f != 0) {
                try SERIES.redeemFix(id, f, owner) {
                    ++done["Fix redeemed"];
                    // Never more than its exact part of the FV of all Fix.
                    if ((VAULT.balanceOf(owner) - shares) * s.packsAtSettlement > s.fixShares * f) {
                        _gain("redeem Fix");
                    }
                } catch (bytes memory reason) {
                    _refused("redeem Fix", reason);
                }
            }
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- checks

    /// @dev Nothing in this market breaks a limit of the reports, so a true report is always taken.
    function _notAccepted(ReportKind kind) internal override {
        ++failures;
        lastFailure = abi.encode(VAULT.holdReasons());
        lastFailedAction = kind == ReportKind.Hourly ? bytes32("hourly report") : bytes32("report");
    }

    /// @dev A round that may be finalized from the status before must not be refused for a status that
    /// only its own finalization causes.
    function _finalizeRefused(Status before, bytes memory reason) private {
        bool allowed =
            before == Status.Normal || before == Status.NoShort || before == Status.Emergency;
        // The pool of this world always takes trades, so a round whose trades had their time and patience
        // is final; waiting for its trades then means it never will be.
        uint64 hour = QUEUE.openRound();
        uint256 patience = hour + P.ROUND_ORDER_DEADLINE + P.ENTRY_ASSET_PATIENCE + 1 hours;
        if (
            allowed && vm.getBlockTimestamp() > patience
                && bytes4(reason) == IVaultErrors.AssetTradeIncomplete.selector
        ) {
            ++failures;
            lastFailure = reason;
            lastFailedAction = "round never final";
            return;
        }
        if (
            allowed && bytes4(reason) == IVaultErrors.StatusForbids.selector
                && uint8(reason[reason.length - 1]) != uint8(before)
        ) {
            ++failures;
            lastFailure = reason;
            lastFailedAction = "round blocked by itself";
            return;
        }
        _refused("finalize round", reason);
    }

    /// @dev A choice of the contracts is allowed. What no rule chooses is a failure.
    function _refused(bytes32 action, bytes memory reason) internal {
        bytes4 selector = bytes4(reason);
        if (reason.length >= 4 && !_unexplained(selector)) {
            ++done["refused"];
            lastRefusal[action] = selector;
            return;
        }
        ++failures;
        lastFailure = reason;
        lastFailedAction = action;
    }

    /// @dev Panics, string reasons, empty reasons, failed transfers and overflows of a cast.
    function _unexplained(bytes4 selector) private pure returns (bool) {
        return selector == 0x4e487b71 // Panic(uint256)
            || selector == 0x08c379a0 // Error(string)
            || selector == 0xe450d38c // ERC20InsufficientBalance
            || selector == 0xfb8f41b2 // ERC20InsufficientAllowance
            || selector == 0x5274afe7 // SafeERC20FailedOperation
            || selector == 0x6dfcc650 // SafeCastOverflowedUintDowncast
            || selector == 0xa8ce4432 // SafeCastOverflowedIntToUint
            || selector == 0x24775e06 // SafeCastOverflowedUintToInt
            || selector == 0x327269a7; // SafeCastOverflowedIntDowncast
    }

    /// @dev The price of a share does not fall by more than one unit of rounding.
    function _noDrop(bytes32 action, uint256 before) internal {
        if (VAULT.sharePrice() + 1 < before) {
            ++priceDrops;
            lastDrop = action;
        }
    }

    function _gain(bytes32 action) private {
        ++roundingGains;
        lastRoundingGain = action;
    }

    /// @dev The peak of the fee never falls.
    function _watchPeak(bytes32 action) private {
        (,, int256 peak) = VAULT.fees();
        if (peak < highestPeak) {
            ++peakDrops;
            lastDrop = action;
        }
        if (peak > highestPeak) highestPeak = peak;
    }

    function _fees() private view returns (uint256) {
        (uint256 cash, uint256 receivable,) = VAULT.fees();
        return cash + receivable;
    }

    function _user(uint256 seed) internal view returns (address) {
        return users[seed % users.length];
    }

    /// @dev One step in four is tiny, where rounding matters most.
    function _amount(uint256 seed, uint256 most) internal pure returns (uint256) {
        return bound(seed, 1, seed % 4 == 0 ? Math.min(most, 100) : most);
    }
}
