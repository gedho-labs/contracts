// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {
    Book,
    Command,
    CommandKind,
    Fill,
    HoldReason,
    Report,
    ReportKind,
    Status
} from "../../src/types/GedhoTypes.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {MockPool} from "../mocks/MockPool.sol";
import {TickPrice} from "../mocks/TickPrice.sol";
import {ReferenceBook} from "./ReferenceBook.sol";
import {ReferenceReports} from "./ReferenceReports.sol";

/// @notice What the vault should conclude from the mocks: whether a report counts, which status
/// follows, and which protection can be used. It holds no money and has one book, without rounds,
/// tickets and costs. The test moves the money and tells it.
contract ReferenceVault {
    using ReferenceBook for Book;

    /// @dev Only for tests, so `forge build --sizes` leaves it out.
    bool public constant IS_TEST = true;

    enum Outcome {
        Waiting,
        Accepted,
        Mismatch,
        Limit
    }

    uint256 private constant LIGHTER_MIN_DEPOSIT = 1e6;

    IAggregatorV3 private immutable FEED;
    MockPool private immutable POOL;
    IZkLighter private immutable LIGHTER;
    uint256 private immutable SCALE;
    uint256 private immutable LOT;
    uint256 private immutable WORST;
    MarketTerms private _terms;

    Book private _book;
    int256 public fundingIndex;
    uint256 public supply;
    uint256 public totalSent;
    uint256 public totalReceived;

    uint64 public lastNumber;
    uint64 public lastTime;
    uint64 public lastHour;
    uint64 public allowanceUntil;
    /// @dev Sum of the funding rates until each hour. The windows do not look before `_windowStart`.
    int256[] private _sums = [int256(0)];
    uint256 private _windowStart;
    bytes[2] private _slots;
    uint64 public exceptionalReadyAt;
    uint64 private _approvedAllowance;

    Command[] private _commands;
    uint256 private _guardCommand;
    uint256 private _exitCommand;
    uint256 private _resetReserve;
    bool private _resetPrepared;
    bool private _ready;
    /// @dev The last Reopen was as large as 2x needs.
    bool private _reopenIsFull;
    bool public seriesOpen;

    Status public baseStatus = Status.NoShort;
    uint256 private _stickyHolds;
    uint64 public positionHeldSince;
    uint64 public lostShortAt;

    error BadReport(string reason);
    error PriceStale();
    error PriceDeviates();
    error BadSwap();
    error NotAllowed();
    error CapitalMissing(uint256 missing);

    constructor(IGedhoMarket market, IZkLighter lighter) {
        _terms = market.terms();
        FEED = IAggregatorV3(_terms.priceFeed);
        POOL = MockPool(_terms.pool);
        LIGHTER = lighter;
        SCALE = market.valueScale();
        LOT = market.shortLot();
        WORST = 10_000 + uint256(_terms.swapToleranceBps);
    }

    // ---------------------------------------------------------------- money

    /// @notice First money, `collateral` of it sent to Lighter.
    function seed(uint256 amount, uint256 collateral, uint256 supply_) external {
        _book.capitalCash = amount - collateral;
        _book.collateral = int256(collateral);
        _begin(collateral, supply_);
    }

    /// @notice Begins with an open position whose collateral was sent to Lighter.
    function begin(Book calldata b, uint256 supply_) external {
        _book = b;
        _begin(uint256(b.collateral), supply_);
        baseStatus = Status.Normal;
    }

    /// @notice ETH was traded for a command.
    function swapped(uint256 id, bool soldAsset, uint256 eth, uint256 usdg) external {
        Command storage c = _commands[id - 1];
        if (
            baseStatus == Status.WindDown || c.finished || c.sellsAsset != soldAsset
                || c.assetTraded + eth > c.assetLimit
        ) {
            revert NotAllowed();
        }
        if (soldAsset ? usdg < leastUsdg(eth) : eth < leastEth(usdg)) revert BadSwap();
        c.assetTraded += eth;
        if (soldAsset) _sold(eth, usdg);
        else (_book.asset, _book.capitalCash) = (_book.asset + eth, _book.capitalCash - usdg);
    }

    /// @notice Anyone sold ETH that has lost its short.
    function soldAfterTrigger(uint256 eth, uint256 usdg) external {
        if (eth > sellableEth()) revert NotAllowed();
        if (usdg < leastUsdg(eth)) revert BadSwap();
        _cutAlignments();
        if (_held(HoldReason.GUARD)) _commands[_guardCommand - 1].assetTraded += eth;
        _sold(eth, usdg);
        _judge();
    }

    /// @notice Least USDG for ETH that is sold. Needs a price both sources agree on.
    function leastUsdg(uint256 eth) public view returns (uint256) {
        return Math.ceilDiv(eth * assetPrice() * (10_000 - _terms.swapToleranceBps), SCALE * 10_000);
    }

    /// @notice Least ETH for USDG that is paid.
    function leastEth(uint256 usdg) public view returns (uint256) {
        return Math.ceilDiv(usdg * SCALE * 10_000, assetPrice() * WORST);
    }

    /// @notice Capital and debt of the box that go to Lighter now. Lighter takes no less than 1 USDG.
    function depositable() public view returns (uint256 capital, uint256 debt) {
        if (_held(HoldReason.EMERGENCY_EXIT) || baseStatus == Status.Emergency) return (0, 0);
        if (baseStatus == Status.WindDown || _stopped()) return (0, 0);
        if (baseStatus == Status.NoShort && !_isOpen(CommandKind.Reopen)) return (0, 0);
        uint256 reserve;
        for (uint256 i; i < _commands.length; ++i) {
            Command memory c = _commands[i];
            if (!c.finished && !c.sellsAsset) {
                reserve += _cost(c.assetLimit - c.assetTraded, _lastPrice());
            }
        }
        // The purchase of a reset is the same money as the one prepared for.
        reserve = Math.max(reserve, _resetReserve);
        if (_book.capitalCash > reserve) capital = _book.capitalCash - reserve;
        if (_book.boxReceivable < 0) {
            debt = Math.min(uint256(-_book.boxReceivable), _book.boxCash);
        }
        if (capital + debt < LIGHTER_MIN_DEPOSIT) return (0, 0);
    }

    function depositedCollateral() external returns (uint256 amount) {
        (uint256 capital, uint256 debt) = depositable();
        amount = capital + debt;
        _book.capitalCash -= capital;
        _book.collateral += int256(capital);
        _book.boxCash -= debt;
        _book.boxReceivable += int256(debt);
        totalSent += amount;
    }

    function receivedFunding(uint256 amount) external {
        _book.boxReceivable -= int256(amount);
        _book.boxCash += amount;
        totalReceived += amount;
    }

    function receivedCapital(uint256 amount) external {
        _book.collateral -= int256(amount);
        _book.capitalCash += amount;
        totalReceived += amount;
    }

    // ---------------------------------------------------------------- operator

    function canAdjust() public view returns (bool) {
        if (!_canStart() || !_fresh() || baseStatus != Status.Normal || _book.shortSize == 0) {
            return false;
        }
        return _risenBy(repairIsDue() ? _terms.guardRiseBps : _terms.adjustRiseBps, chainlink());
    }

    function startAdjustment() external returns (uint256 id) {
        if (!canAdjust()) revert NotAllowed();
        uint256 size = reduction();
        return _issue(CommandKind.Adjust, false, size, true, size);
    }

    function canAlign() public view returns (bool) {
        return
            _canStart() && _fresh() && baseStatus == Status.Normal && outOfBalance()
                && !repairIsDue();
    }

    /// @notice Reduces the larger side. With too much ETH the command has no size.
    function startAlign() external returns (uint256 id) {
        if (!canAlign()) revert NotAllowed();
        if (_book.shortSize > _book.asset) {
            return _issue(CommandKind.Align, false, _excessShort(), true, 0);
        }
        return _issue(CommandKind.Align, false, 0, true, _book.asset - _book.shortSize);
    }

    /// @notice Puts the box into the capital.
    /// @return missing Money that must come from Lighter to buy ETH.
    function prepareReset() external returns (uint256 missing) {
        if (!_canReset() || openCommands() != 0) revert NotAllowed();
        _book.capitalCash += _book.boxCash;
        _book.collateral += _book.boxReceivable;
        (_book.boxCash, _book.boxReceivable) = (0, 0);
        uint256 target = _targetShort();
        _resetReserve = target > _book.asset ? _cost(target - _book.asset, chainlink()) : 0;
        _resetPrepared = true;
        if (_resetReserve > _book.capitalCash) missing = _resetReserve - _book.capitalCash;
    }

    function startReset() external returns (uint256 id) {
        if (!_canStart() || !_canReset() || !_resetPrepared) revert NotAllowed();
        uint256 target = _targetShort();
        uint256 need = target > _book.asset ? _cost(target - _book.asset, chainlink()) : 0;
        if (need > _book.capitalCash) revert CapitalMissing(need - _book.capitalCash);
        bool opens = target > _book.shortSize;
        uint256 size = opens ? target - _book.shortSize : _book.shortSize - target;
        bool sells = _book.asset > target;
        uint256 eth = sells ? _book.asset - target : target - _book.asset;
        return _issue(CommandKind.Reset, opens, size, sells, eth);
    }

    function canReopen() public view returns (bool) {
        if (!_canStart() || status() != Status.NoShort) return false;
        return _book.asset < LOT || block.timestamp <= lostShortAt + P.REOPEN_WINDOW;
    }

    function startReopen() external returns (uint256 id) {
        if (!canReopen()) revert NotAllowed();
        uint256 size = reopenSize();
        _reopenIsFull = size == _targetShort();
        bool sells = _book.asset > size;
        uint256 eth = sells ? _book.asset - size : size - _book.asset;
        return _issue(CommandKind.Reopen, true, size, sells, eth);
    }

    /// @notice Two thirds of the value, but no more than the ETH that can be bought.
    function reopenSize() public view returns (uint256) {
        uint256 most = _book.asset + _book.capitalCash * SCALE * 10_000 / (WORST * chainlink());
        return Math.min(_targetShort(), most / LOT * LOT);
    }

    // ---------------------------------------------------------------- anyone

    /// @notice Closes a command that reports settled. One without an order is settled when its ETH is
    /// traded, after its deadline, or for an operator.
    function finishCommand(uint256 id, bool byOperator) external {
        Command storage c = _commands[id - 1];
        bool settled = c.reported;
        if (c.size == 0 && !c.sentByContract) {
            settled =
                byOperator || block.timestamp >= c.deadline || c.assetLimit - c.assetTraded < LOT;
        }
        if (baseStatus == Status.WindDown || c.finished || !settled) revert NotAllowed();
        c.finished = true;
        if (id == _guardCommand) {
            _release(HoldReason.GUARD);
            (_guardCommand, _book.assetToSell) = (0, 0);
        }
        if (id == _exitCommand) {
            _release(HoldReason.EMERGENCY_EXIT);
        }
        if (c.kind == CommandKind.Reopen) _finishReopen(c);
        if (c.kind == CommandKind.Reset) {
            (_resetReserve, _resetPrepared) = (0, false);
            _setReady(c.filledSize == c.size);
        }
        _judge();
    }

    function canGuard(uint80 earlierRound) public view returns (bool) {
        if (_stopped() || baseStatus != Status.Normal || _book.shortSize == 0) return false;
        if (_held(HoldReason.GUARD) || _held(HoldReason.EMERGENCY_EXIT)) return false;
        if (!_fresh() || !_risenBy(_terms.guardRiseBps, chainlink())) return false;
        if (operatorSilent()) return true;
        uint256 moment = block.timestamp - P.GUARD_SUSTAINED;
        return ReferenceReports.inForce(FEED, earlierRound, moment, moment)
            && _risenBy(_terms.adjustRiseBps, _roundPrice(earlierRound));
    }

    function guard(uint80 earlierRound) external returns (uint256 id) {
        if (!canGuard(earlierRound)) revert NotAllowed();
        _cutOperatorCommands();
        uint256 size = reduction();
        _book.assetToSell = Math.min(size, _book.asset);
        id = _issueByContract(CommandKind.Guard, size);
        _commands[id - 1].assetLimit = _book.assetToSell;
        _guardCommand = id;
        _stickyHolds |= HoldReason.GUARD;
    }

    function canExitInEmergency() public view returns (bool) {
        return !_stopped() && baseStatus == Status.Normal && _book.shortSize > 0 && operatorSilent()
            && _fresh() && !_held(HoldReason.EMERGENCY_EXIT)
            && _risenBy(_terms.emergencyRiseBps, chainlink());
    }

    function emergencyExit() external returns (uint256 id) {
        if (!canExitInEmergency()) revert NotAllowed();
        id = _closeEverything(CommandKind.EmergencyExit);
        _exitCommand = id;
        _stickyHolds |= HoldReason.EMERGENCY_EXIT;
    }

    /// @notice ETH that anyone may sell because it has lost its short.
    function sellableEth() public view returns (uint256) {
        if (baseStatus == Status.WindDown || _isOpen(CommandKind.Reopen)) return 0;
        for (uint256 i; i < _commands.length; ++i) {
            Command memory c = _commands[i];
            if (!c.finished && c.sentByContract && c.kind == CommandKind.Align) return 0;
        }
        if (_held(HoldReason.GUARD)) return Math.min(_book.assetToSell, _book.asset);
        if (_held(HoldReason.EMERGENCY_EXIT) || baseStatus == Status.Emergency) return _book.asset;
        if (!_lossIsDue()) return 0;
        return _book.asset > _book.shortSize ? _book.asset - _book.shortSize : 0;
    }

    function canPublicAlign() public view returns (bool) {
        return !_stopped() && _fresh() && baseStatus == Status.Normal && repairIsDue()
            && _book.shortSize > _book.asset;
    }

    /// @return id Zero when it only ended a command of the operator.
    function publicAlign() external returns (uint256 id) {
        if (!canPublicAlign()) revert NotAllowed();
        for (uint256 i; i < _commands.length; ++i) {
            Command memory c = _commands[i];
            if (c.finished) continue;
            bool repair = c.kind == CommandKind.Adjust || c.kind == CommandKind.Align;
            if (c.sentByContract || !repair) revert NotAllowed();
            _cutOperatorCommands();
            return 0;
        }
        return _issueByContract(CommandKind.Align, _excessShort());
    }

    function repeatClose() external returns (uint256 id) {
        if (_stopped() || baseStatus != Status.Emergency) revert NotAllowed();
        if (_book.shortSize == 0 || openCommands() != 0) revert NotAllowed();
        return _issueByContract(CommandKind.AdminClose, _book.shortSize);
    }

    function canWindDown() public view returns (bool) {
        return baseStatus != Status.WindDown
            && (_stopped() || (supply != 0 && block.timestamp > lastHour + P.WIND_DOWN_AFTER));
    }

    function startWindDown() external {
        if (!canWindDown()) revert NotAllowed();
        _setBase(Status.WindDown);
        _judge();
    }

    // ---------------------------------------------------------------- admin

    function closeAll() external returns (uint256 id) {
        if (_stopped() || baseStatus == Status.WindDown) revert NotAllowed();
        id = _closeEverything(CommandKind.AdminClose);
        _release(HoldReason.EMERGENCY_EXIT);
        _setBase(Status.Emergency);
        _judge();
    }

    /// @notice Starts the waiting time for the two equal reports that are held.
    function approveExceptional(uint64 fundingUntil) external {
        uint256 readyAt = block.timestamp + P.EXCEPTIONAL_REPORT_DELAY;
        if (!_held(HoldReason.REPORT_LIMIT) || !_sameSlots()) revert NotAllowed();
        if (fundingUntil > readyAt + P.MAX_FUNDING_ALLOWANCE) revert NotAllowed();
        (exceptionalReadyAt, _approvedAllowance) = (uint64(readyAt), fundingUntil);
    }

    function executeExceptional(Report memory r) external {
        if (baseStatus == Status.WindDown || exceptionalReadyAt == 0) revert NotAllowed();
        if (block.timestamp < exceptionalReadyAt) revert NotAllowed();
        if (keccak256(abi.encode(r)) != keccak256(_slots[0])) revert NotAllowed();
        if (_approvedAllowance > allowanceUntil) allowanceUntil = _approvedAllowance;
        _apply(r, true);
    }

    // ---------------------------------------------------------------- series

    function openSeries() external {
        if (_stopped() || status() != Status.Normal) revert NotAllowed();
        if (!readyForSeries() || seriesOpen) revert NotAllowed();
        (seriesOpen, _ready) = (true, false);
        (_resetReserve, _resetPrepared) = (0, false);
    }

    function settleSeries() external {
        (seriesOpen, _ready) = (false, false);
    }

    /// @notice A reset or an opening at 2x was filled completely, nothing is open, and ETH is still near
    /// its price at 2x.
    function readyForSeries() public view returns (bool) {
        return _ready && openCommands() == 0 && priceIsGood() && _nearReference();
    }

    function _nearReference() private view returns (bool) {
        uint256 reference_ = referencePrice();
        uint256 difference = SignedMath.abs(int256(_lastPrice()) - int256(reference_));
        return reference_ != 0 && difference <= reference_ * P.SERIES_OPEN_TOLERANCE_BPS / 10_000;
    }

    // ---------------------------------------------------------------- reports

    /// @notice Both reporters send a report, the operator first.
    function receiveReports(Report memory a, Report memory b) external returns (Outcome outcome) {
        outcome = submit(0, a);
        if (outcome != Outcome.Accepted) outcome = submit(1, b);
    }

    /// @notice One reporter sends a report or replaces it. Both are compared when both are there.
    function submit(uint8 slot, Report memory r) public returns (Outcome) {
        if (baseStatus == Status.WindDown) revert BadReport("wind-down");
        _checkForm(r);
        _slots[slot] = abi.encode(r);
        exceptionalReadyAt = 0;
        if (_slots[1 - slot].length == 0) return Outcome.Waiting;
        Report memory a = abi.decode(_slots[0], (Report));
        Report memory b = abi.decode(_slots[1], (Report));
        if (!ReferenceReports.matches(a, b, LOT)) {
            _stickyHolds |= HoldReason.REPORT_MISMATCH;
            return Outcome.Mismatch;
        }
        _release(HoldReason.REPORT_MISMATCH);
        bool[] memory opens = new bool[](a.fills.length);
        for (uint256 i; i < opens.length; ++i) {
            opens[i] = command(a.fills[i].commandId).opensShort;
        }
        r = ReferenceReports.merge(a, b, opens);
        if (limitsBroken(r) != 0) {
            _stickyHolds |= HoldReason.REPORT_LIMIT;
            return Outcome.Limit;
        }
        _apply(r, false);
        return Outcome.Accepted;
    }

    /// @notice Short and cash a report should show, before any forced closing, and the base of the
    /// tolerances.
    function simulate(Report memory r)
        public
        view
        returns (int256 shortSize, int256 cash, uint256 notional)
    {
        uint256 price = chainlink();
        Book memory b = _book;
        cash = b.collateral + b.shortNotional + b.adjustment + b.boxReceivable + r.funding
            + int256(r.depositsCredited) - int256(totalSent) + int256(totalReceived)
            - int256(r.withdrawalsExecuted);
        shortSize = int256(b.shortSize);
        for (uint256 i; i < r.fills.length; ++i) {
            Command memory c = command(r.fills[i].commandId);
            (uint256 size, uint256 value) = _added(c, r.fills[i]);
            shortSize += c.opensShort ? int256(size) : -int256(size);
            cash += c.opensShort ? int256(value) : -int256(value);
        }
        int256 left = shortSize - (r.liquidated ? int256(r.liquidatedSize) : int256(0));
        notional = uint256(
            ReferenceBook.valueDown(
                uint256(SignedMath.max(int256(b.shortSize), SignedMath.max(left, 0))), price, SCALE
            )
        );
    }

    /// @notice One bit for each limit: 0 hour, 1 day, 2 month, 3 short, 4 fill price, 5 fill size,
    /// 6 cash, 7 forced closing that the books do not explain.
    function limitsBroken(Report memory r) public view returns (uint256 bits) {
        (int256 shortSize, int256 cash, uint256 notional) = simulate(r);
        bits = _fundingBits(r, notional) | _fillBits(r);
        if (shortSize < 0) return bits | 1 << 5;

        bool believable;
        if (r.liquidated) {
            uint256 price = _roundPrice(r.liquidationRoundId);
            if (int256(r.liquidatedSize) > shortSize) return bits | 1 << 7;
            believable = _believable(r, shortSize, cash);
            int256 least = ReferenceBook.valueDown(r.shortSize, price, SCALE)
                * int256(10_000 - uint256(_terms.fillPriceToleranceBps)) / 10_000;
            if (believable && r.cash < least) bits |= 1 << 7;
            if (
                !believable
                    && !_priceFits(
                        r.liquidatedSize, r.liquidatedNotional, price, _terms.fillPriceToleranceBps
                    )
            ) bits |= 1 << 7;
            shortSize -= int256(r.liquidatedSize);
            cash -= int256(r.liquidatedNotional);
        }

        uint256 tolerance = Math.max(
            _terms.positionTolerance, uint256(shortSize) * P.POSITION_TOLERANCE_BPS / 10_000
        );
        if (SignedMath.abs(int256(r.shortSize) - shortSize) > tolerance) bits |= 1 << 3;

        tolerance =
            Math.max(P.CASH_TOLERANCE_MIN, _cashBase(notional) * P.CASH_TOLERANCE_BPS / 10_000);
        int256 difference = r.cash - cash;
        if (difference > int256(tolerance) || (!believable && -difference > int256(tolerance))) {
            bits |= 1 << 6;
        }
    }

    /// @notice Sum of the funding rates of the last hours, 1e18 is 100%.
    function fundingWindow(uint256 hours_) public view returns (int256) {
        uint256 last = _sums.length - 1;
        uint256 from = last - _windowStart > hours_ ? last - hours_ : _windowStart;
        return _sums[last] - _sums[from];
    }

    // ---------------------------------------------------------------- status

    function status() public view returns (Status) {
        if (baseStatus == Status.WindDown || baseStatus == Status.Emergency) return baseStatus;
        return holdReasons() != 0 ? Status.Held : baseStatus;
    }

    function holdReasons() public view returns (uint256 reasons) {
        reasons = _stickyHolds;
        if (supply != 0 && block.timestamp > lastHour + P.REPORT_LATE_AFTER) {
            reasons |= HoldReason.REPORT_LATE;
        }
        if (!priceIsGood()) reasons |= HoldReason.PRICE;
    }

    /// @notice Outside of the tolerance, ETH and short differ too much.
    function outOfBalance() public view returns (bool) {
        uint256 tolerance =
            Math.max(_terms.positionTolerance, _book.asset * P.POSITION_TOLERANCE_BPS / 10_000);
        return SignedMath.abs(int256(_book.asset) - int256(_book.shortSize)) > tolerance;
    }

    /// @notice The operator had 30 minutes to remove a difference.
    function repairIsDue() public view returns (bool) {
        return _held(HoldReason.POSITION) && block.timestamp >= positionHeldSince + P.REPAIR_WINDOW;
    }

    function operatorSilent() public view returns (bool) {
        return block.timestamp > lastHour + P.OPERATOR_SILENT_AFTER;
    }

    // ---------------------------------------------------------------- views

    function book() external view returns (Book memory) {
        return _book;
    }

    function nav() public view returns (int256) {
        Book memory b = _book;
        return b.nav(_lastPrice(), SCALE);
    }

    function equity() external view returns (int256) {
        Book memory b = _book;
        return b.equity(_lastPrice(), SCALE);
    }

    function sharePrice() external view returns (uint256) {
        Book memory b = _book;
        return b.sharePrice(_lastPrice(), supply, SCALE);
    }

    function marginRatio() external view returns (int256) {
        Book memory b = _book;
        return b.marginRatio(_lastPrice(), SCALE);
    }

    function referencePrice() public view returns (uint256) {
        Book memory b = _book;
        return b.referencePrice(SCALE);
    }

    function reduction() public view returns (uint256) {
        Book memory b = _book;
        return b.reduction(chainlink(), SCALE, LOT);
    }

    function command(uint256 id) public view returns (Command memory) {
        if (id == 0 || id > _commands.length) revert BadReport("unknown command");
        return _commands[id - 1];
    }

    function openCommands() public view returns (uint256 n) {
        for (uint256 i; i < _commands.length; ++i) {
            if (!_commands[i].finished) ++n;
        }
    }

    /// @notice Worst price of an order sent by the contract, 8 decimals.
    function worstOrderPrice() external view returns (uint256) {
        uint256 price = _lastPrice();
        if (!_fresh()) return price * P.OLD_PRICE_MULTIPLE;
        return Math.ceilDiv(price * (10_000 + _terms.contractOrderToleranceBps), 10_000);
    }

    /// @notice Chainlink price, refused when it is bad or old.
    function chainlink() public view returns (uint256) {
        if (!_fresh()) revert PriceStale();
        return _lastPrice();
    }

    /// @notice Price on which Chainlink and the pool agree.
    function assetPrice() public view returns (uint256) {
        uint256 price = chainlink();
        if (!priceIsGood()) revert PriceDeviates();
        return price;
    }

    /// @notice Chainlink is fresh and within 1% of the average of the pool.
    function priceIsGood() public view returns (bool) {
        if (!_fresh()) return false;
        uint256 price = _lastPrice();
        uint256 average = poolAverage();
        uint256 difference = SignedMath.abs(int256(price) - int256(average));
        return difference * 10_000 <= average * _terms.twapToleranceBps;
    }

    function poolAverage() public view returns (uint256) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = P.TWAP_WINDOW;
        (int56[] memory c,) = POOL.observe(ago);
        int24 tick = int24(ReferenceBook.floorDiv(c[1] - c[0], P.TWAP_WINDOW));
        return TickPrice.usdOf(TickPrice.sqrtAt(tick), POOL.token0() != POOL.USDG());
    }

    // ---------------------------------------------------------------- private: commands

    function _begin(uint256 sent, uint256 supply_) private {
        supply = supply_;
        totalSent = sent;
        lastHour = uint64(block.timestamp / 1 hours * 1 hours);
        lastTime = uint64(block.timestamp);
    }

    function _sold(uint256 eth, uint256 usdg) private {
        _book.asset -= eth;
        _book.capitalCash += usdg;
        _book.assetToSell -= Math.min(_book.assetToSell, eth);
    }

    /// @dev One command of the operator at a time, and not shortly before the next hour.
    function _canStart() private view returns (bool) {
        return
            !_stopped() && openCommands() == 0
                && block.timestamp + P.MIN_COMMAND_TIME <= _nextHour();
    }

    function _canReset() private view returns (bool) {
        return !_stopped() && status() == Status.Normal && !seriesOpen;
    }

    function _issue(CommandKind kind, bool opens, uint256 size, bool sells, uint256 eth)
        private
        returns (uint256 id)
    {
        Command memory c;
        c.kind = kind;
        c.opensShort = opens;
        c.size = size;
        c.sellsAsset = sells;
        c.assetLimit = eth;
        c.issuedAt = uint64(block.timestamp);
        c.deadline = uint64(Math.min(block.timestamp + P.COMMAND_LIFETIME, _nextHour() - 1));
        _commands.push(c);
        return _commands.length;
    }

    function _issueByContract(CommandKind kind, uint256 size) private returns (uint256 id) {
        Command memory c;
        c.kind = kind;
        c.sentByContract = true;
        c.size = size;
        c.sellsAsset = true;
        c.issuedAt = uint64(block.timestamp);
        _commands.push(c);
        return _commands.length;
    }

    function _closeEverything(CommandKind kind) private returns (uint256 id) {
        _cutOperatorCommands();
        _release(HoldReason.GUARD);
        _book.assetToSell = 0;
        (_guardCommand, _exitCommand) = (0, 0);
        return _issueByContract(kind, _book.shortSize);
    }

    /// @dev Fills of the operator count until now only.
    function _cutOperatorCommands() private {
        for (uint256 i; i < _commands.length; ++i) {
            Command storage c = _commands[i];
            if (!c.finished && !c.sentByContract && c.deadline > block.timestamp) {
                c.deadline = uint64(block.timestamp);
            }
        }
    }

    /// @dev A public sale ends an alignment of the operator, so that the same ETH is not sold twice.
    function _cutAlignments() private {
        for (uint256 i; i < _commands.length; ++i) {
            Command storage c = _commands[i];
            bool align = !c.finished && !c.sentByContract && c.kind == CommandKind.Align;
            if (align && c.deadline > block.timestamp) c.deadline = uint64(block.timestamp);
        }
    }

    function _finishReopen(Command memory c) private {
        if (_book.shortSize == 0) {
            if (_book.asset >= LOT && lostShortAt == 0) {
                lostShortAt = uint64(block.timestamp);
            }
            return;
        }
        if (baseStatus == Status.NoShort) _setBase(Status.Normal);
        lostShortAt = 0;
        _setReady(c.filledSize == c.size && _reopenIsFull);
    }

    function _setReady(bool filled) private {
        _ready = filled && baseStatus == Status.Normal && !seriesOpen && !outOfBalance();
    }

    function _isOpen(CommandKind kind) private view returns (bool) {
        for (uint256 i; i < _commands.length; ++i) {
            if (!_commands[i].finished && _commands[i].kind == kind) return true;
        }
        return false;
    }

    /// @dev Commands that close everything have no size in the order.
    function _isWhole(Command memory c) private pure returns (bool) {
        return c.kind == CommandKind.EmergencyExit || c.kind == CommandKind.AdminClose;
    }

    function _nextHour() private view returns (uint256) {
        return (block.timestamp / P.ROUND_LENGTH + 1) * P.ROUND_LENGTH;
    }

    function _targetShort() private view returns (uint256) {
        return uint256(nav()) * 2 * SCALE / (3 * chainlink()) / LOT * LOT;
    }

    function _excessShort() private view returns (uint256) {
        return Math.ceilDiv(_book.shortSize - _book.asset, LOT) * LOT;
    }

    /// @dev Money kept to buy ETH at the worst price that is accepted.
    function _cost(uint256 eth, uint256 price) private view returns (uint256) {
        return Math.ceilDiv(eth * price * WORST, SCALE * 10_000);
    }

    // ---------------------------------------------------------------- private: reports

    function _sameSlots() private view returns (bool) {
        return keccak256(_slots[0]) == keccak256(_slots[1]);
    }

    function _checkForm(Report memory r) private view {
        if (r.number != lastNumber + 1) revert BadReport("number");
        if (r.time > block.timestamp || r.time <= lastTime) revert BadReport("time");
        uint64 next = lastHour + uint64(P.ROUND_LENGTH);
        if (r.kind == ReportKind.Hourly) {
            if (r.time != next) revert BadReport("time");
        } else {
            if (r.time > next) revert BadReport("time");
            if (r.funding != 0 || r.time % P.ROUND_LENGTH == 0) revert BadReport("funding");
        }
        if (
            r.liquidated
                && (r.liquidatedSize == 0
                    || !ReferenceReports.inForce(FEED, r.liquidationRoundId, lastTime, r.time))
        ) revert BadReport("price round");
        uint256 i = _checkFills(r, 0, false);
        i = _checkFills(r, i, true);
        if (i != r.fills.length) revert BadReport("fill");
    }

    /// @dev Every command issued until the time of the report and not reported as done, once, in the
    /// order of their ids.
    function _checkFills(Report memory r, uint256 i, bool byContract)
        private
        view
        returns (uint256)
    {
        for (uint256 id = 1; id <= _commands.length; ++id) {
            Command memory o = _commands[id - 1];
            if (o.reported || o.finished || o.sentByContract != byContract || o.issuedAt > r.time) {
                continue;
            }
            if (!byContract && o.size == 0) continue;
            if (i == r.fills.length || r.fills[i].commandId != id) revert BadReport("fill");
            Fill memory f = r.fills[i++];
            if (f.size < o.filledSize || f.notional + P.REPORT_TOLERANCE_USDG < o.filledNotional) {
                revert BadReport("fill");
            }
            if (f.done && !byContract && r.time < o.deadline && f.size < o.size) {
                revert BadReport("fill");
            }
            if (f.size == o.filledSize) {
                if (f.notional > o.filledNotional + P.REPORT_TOLERANCE_USDG) {
                    revert BadReport("fill");
                }
            } else if (!ReferenceReports.inForce(FEED, f.priceRoundId, o.issuedAt, r.time)) {
                revert BadReport("price round");
            }
        }
        return i;
    }

    function _fundingBits(Report memory r, uint256 notional) private view returns (uint256 bits) {
        if (r.kind != ReportKind.Hourly) return 0;
        if (notional == 0) return r.funding == 0 ? 0 : 1;
        if (SignedMath.abs(r.funding) * 1e18 > _terms.fundingLimitHour * notional) bits |= 1;
        if (r.time <= allowanceUntil) return bits;
        int256 rate = ReferenceBook.floorDiv(r.funding * 1e18, notional);
        int256 day = fundingWindow(P.FUNDING_WINDOW_DAY - 1) + rate;
        int256 month = fundingWindow(P.FUNDING_WINDOW_MONTH - 1) + rate;
        if (SignedMath.abs(day) > _terms.fundingLimitDay) bits |= 1 << 1;
        if (SignedMath.abs(month) > _terms.fundingLimitMonth) bits |= 1 << 2;
    }

    function _fillBits(Report memory r) private view returns (uint256 bits) {
        for (uint256 i; i < r.fills.length; ++i) {
            Fill memory f = r.fills[i];
            Command memory c = command(f.commandId);
            (uint256 size, uint256 value) = _added(c, f);
            if (size > 0) {
                uint256 bps = c.sentByContract
                    ? _terms.contractOrderToleranceBps
                    : _terms.fillPriceToleranceBps;
                if (!_priceFits(size, value, _roundPrice(f.priceRoundId), bps)) bits |= 1 << 4;
            }
            if (f.size > c.size && !_isWhole(c)) bits |= 1 << 5;
        }
    }

    /// @dev What a fill adds to the one before. A cent without a size is not booked.
    function _added(Command memory c, Fill memory f)
        private
        pure
        returns (uint256 size, uint256 value)
    {
        size = f.size - c.filledSize;
        if (size > 0 && f.notional > c.filledNotional) value = f.notional - c.filledNotional;
    }

    function _priceFits(uint256 size, uint256 notional, uint256 price, uint256 bps)
        private
        view
        returns (bool)
    {
        uint256 fair = size * price / SCALE;
        uint256 tolerance = Math.max(fair * bps / 10_000, P.FILL_NOTIONAL_SLACK);
        return SignedMath.abs(int256(notional) - int256(fair)) <= tolerance;
    }

    /// @dev Without a short the cash is compared with two thirds of the value.
    function _cashBase(uint256 notional) private view returns (uint256) {
        if (notional != 0) return notional;
        Book memory b = _book;
        int256 total = b.nav(chainlink(), SCALE);
        return total > 0 ? uint256(total) * 2 / 3 : 0;
    }

    function _apply(Report memory r, bool exceptional) private {
        Book memory b = _book;
        (, int256 cash, uint256 notional) = simulate(r);
        bool believable = exceptional;
        for (uint256 i; i < r.fills.length; ++i) {
            Fill memory f = r.fills[i];
            Command storage c = _commands[f.commandId - 1];
            (uint256 size, uint256 value) = _added(c, f);
            if (c.opensShort) b.openShort(size, value);
            else b.closeShort(Math.min(size, b.shortSize), value);
            c.filledSize += size;
            c.filledNotional += value;
            c.reported = f.done;
        }
        if (r.kind == ReportKind.Hourly) {
            fundingIndex += b.applyFunding(r.funding, supply);
            int256 rate =
                notional == 0 ? int256(0) : ReferenceBook.floorDiv(r.funding * 1e18, notional);
            _sums.push(_sums[_sums.length - 1] + rate);
            if (r.time <= allowanceUntil && r.time + P.ROUND_LENGTH > allowanceUntil) {
                _windowStart = _sums.length - 1;
            }
            lastHour = r.time;
        }
        if (r.liquidated) {
            if (!exceptional) believable = _believable(r, int256(b.shortSize), cash);
            b.closeShort(Math.min(r.liquidatedSize, b.shortSize), r.liquidatedNotional);
            cash -= int256(r.liquidatedNotional);
            if (believable && cash > r.cash) {
                b.adjustment -= cash - r.cash;
                cash = r.cash;
            }
            lostShortAt = uint64(block.timestamp);
        }
        if (exceptional) {
            _reconcile(b, r, cash);
            _windowStart = _sums.length - 1;
            if (baseStatus == Status.NoShort && b.shortSize > 0) _setBase(Status.Normal);
        }
        _book = b;
        (lastNumber, lastTime) = (r.number, r.time);
        delete _slots;
        exceptionalReadyAt = 0;
        _release(HoldReason.REPORT_MISMATCH | HoldReason.REPORT_LIMIT);
        _judge();
    }

    /// @dev The margin of the books was so small that Lighter may have closed at any price.
    function _believable(Report memory r, int256 shortSize, int256 cash)
        private
        view
        returns (bool)
    {
        int256 value = ReferenceBook.valueUp(
            uint256(shortSize), _roundPrice(r.liquidationRoundId), SCALE
        );
        return (cash - value) * 10_000 <= int256(uint256(_terms.liquidationMarginBps)) * value;
    }

    /// @dev Makes the book equal to the report. The unknown size counts at the present price.
    function _reconcile(Book memory b, Report memory r, int256 cash) private view {
        int256 size = int256(r.shortSize) - int256(b.shortSize);
        int256 value = size >= 0
            ? ReferenceBook.valueDown(uint256(size), chainlink(), SCALE)
            : -ReferenceBook.valueUp(uint256(-size), chainlink(), SCALE);
        b.shortSize = r.shortSize;
        b.shortNotional += value;
        int256 rest = r.cash - cash - value;
        if (rest < 0) b.adjustment += rest;
        else b.collateral += rest;
    }

    // ---------------------------------------------------------------- private: status

    function _judge() private {
        if (openCommands() == 0 && _book.shortSize == 0) {
            if (baseStatus == Status.Normal) _loseShort();
            else if (baseStatus == Status.Emergency && _book.asset < LOT) _loseShort();
        }
        if (baseStatus == Status.NoShort && _book.asset < LOT) lostShortAt = 0;
        bool balanced = !outOfBalance();
        if (baseStatus == Status.Normal && balanced) lostShortAt = 0;
        if (baseStatus != Status.Normal || balanced) {
            _release(HoldReason.POSITION);
            positionHeldSince = 0;
        } else if (openCommands() == 0 && !_held(HoldReason.POSITION)) {
            _stickyHolds |= HoldReason.POSITION;
            positionHeldSince = uint64(block.timestamp);
        }
    }

    function _loseShort() private {
        _setBase(Status.NoShort);
        if (_book.asset >= LOT) lostShortAt = uint64(block.timestamp);
    }

    function _setBase(Status next) private {
        baseStatus = next;
        (_resetReserve, _resetPrepared) = (0, false);
        if (next != Status.Normal) _ready = false;
    }

    function _held(uint256 reason) private view returns (bool) {
        return _stickyHolds & reason != 0;
    }

    function _release(uint256 reasons) private {
        _stickyHolds &= ~reasons;
    }

    /// @dev ETH without a short waited long enough for the operator.
    function _lossIsDue() private view returns (bool) {
        return
            repairIsDue() || (lostShortAt != 0 && block.timestamp >= lostShortAt + P.REOPEN_WINDOW);
    }

    function _stopped() private view returns (bool) {
        return LIGHTER.desertMode();
    }

    function _risenBy(uint256 bps, uint256 price) private view returns (bool) {
        return price * 10_000 >= referencePrice() * (10_000 + bps);
    }

    function _fresh() private view returns (bool) {
        try FEED.latestRoundData() returns (uint80, int256 a, uint256, uint256 at, uint80) {
            return a > 0 && block.timestamp <= at + _terms.maxPriceAge;
        } catch {
            return false;
        }
    }

    /// @dev The last positive answer, of any age.
    function _lastPrice() private view returns (uint256) {
        (uint80 id, int256 answer,,,) = FEED.latestRoundData();
        while (answer <= 0) {
            if (uint64(id) == 0) revert PriceStale();
            (, answer,,,) = FEED.getRoundData(--id);
        }
        return uint256(answer);
    }

    function _roundPrice(uint80 roundId) private view returns (uint256) {
        (, int256 answer,,,) = FEED.getRoundData(roundId);
        return uint256(answer);
    }
}
