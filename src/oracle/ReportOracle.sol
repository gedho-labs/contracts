// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {GedhoAccess} from "../control/GedhoAccess.sol";
import {GedhoUpgradeable} from "../control/GedhoUpgradeable.sol";
import {MarketUpgradeable} from "../control/MarketUpgradeable.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IGedhoControl, IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IReportOracle} from "../interfaces/IReportOracle.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {ChainlinkRounds} from "../libraries/ChainlinkRounds.sol";
import {ReportBooks} from "../libraries/ReportBooks.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Command, Fill, HoldReason, Report, ReportKind, Status} from "../types/GedhoTypes.sol";
import {MarketTerms} from "../types/MarketTerms.sol";
import {Approval, OracleState} from "../types/OracleState.sol";

/// @notice Two reporters describe the Lighter accounts of the vault. A report counts when both agree
/// and it is within the limits, or when Admin approved exactly their report and a day passed.
/// It runs behind a UUPS proxy, and everything it stores is in the slot of ERC-7201.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
contract ReportOracle is MarketUpgradeable, IReportOracle {
    using StatusRules for Status;
    using SafeCast for int256;
    using SafeCast for uint256;

    IGedhoVault internal immutable VAULT;
    IAggregatorV3 internal immutable FEED;
    uint256 internal immutable SCALE;
    uint256 internal immutable LOT;
    uint256 internal immutable POSITION_TOLERANCE;
    uint256 internal immutable FUNDING_LIMIT_HOUR;
    uint256 internal immutable FUNDING_LIMIT_DAY;
    uint256 internal immutable FUNDING_LIMIT_MONTH;
    uint256 internal immutable FILL_TOLERANCE_BPS;
    uint256 internal immutable CONTRACT_ORDER_TOLERANCE_BPS;
    uint256 internal immutable LIQUIDATION_MARGIN_BPS;

    /// @custom:storage-location erc7201:gedho.storage.Oracle
    struct OracleStorage {
        OracleState state;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("gedho.storage.Oracle")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ORACLE_STORAGE =
        0xedd1059211d60eb2c98f27825a3730ccc20d9a70ca39b0f565c186c1deffdf00;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IGedhoVault vault, IGedhoControl control) GedhoAccess(control) {
        MarketTerms memory t = vault.market().terms();
        VAULT = vault;
        FEED = IAggregatorV3(t.priceFeed);
        SCALE = vault.market().valueScale();
        LOT = vault.market().shortLot();
        POSITION_TOLERANCE = t.positionTolerance;
        FUNDING_LIMIT_HOUR = t.fundingLimitHour;
        FUNDING_LIMIT_DAY = t.fundingLimitDay;
        FUNDING_LIMIT_MONTH = t.fundingLimitMonth;
        FILL_TOLERANCE_BPS = t.fillPriceToleranceBps;
        CONTRACT_ORDER_TOLERANCE_BPS = t.contractOrderToleranceBps;
        LIQUIDATION_MARGIN_BPS = t.liquidationMarginBps;
    }

    function initialize(address secondReporter_) external override initializer {
        _o().secondReporter = secondReporter_;
    }

    // ---------------------------------------------------------------- upgrade

    function version()
        public
        pure
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (uint256)
    {
        return 1;
    }

    function fingerprint()
        public
        view
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (bytes32)
    {
        bytes memory addresses = abi.encode(CONTROL, VAULT, FEED);
        bytes memory numbers = abi.encode(
            SCALE,
            LOT,
            POSITION_TOLERANCE,
            FUNDING_LIMIT_HOUR,
            FUNDING_LIMIT_DAY,
            FUNDING_LIMIT_MONTH,
            FILL_TOLERANCE_BPS,
            CONTRACT_ORDER_TOLERANCE_BPS,
            LIQUIDATION_MARGIN_BPS
        );
        return keccak256(abi.encode(addresses, numbers));
    }

    // ---------------------------------------------------------------- reports

    function submit(Report calldata report) external override {
        _requireNotWindDown();
        uint8 slot = _slotOf(msg.sender);
        _checkForm(report);
        _o().slots[slot] = abi.encode(report);
        _o().senders[slot] = msg.sender;
        _withdrawApproval();
        emit ReportSubmitted(slot, msg.sender, report.number, report);
        if (!_valid(0) || !_valid(1)) return;

        Report memory a = abi.decode(_o().slots[0], (Report));
        Report memory b = abi.decode(_o().slots[1], (Report));
        if (!_matches(a, b)) {
            VAULT.setReportHold(HoldReason.REPORT_MISMATCH, true);
            emit ReportMismatch(report.number);
            return;
        }
        VAULT.setReportHold(HoldReason.REPORT_MISMATCH, false);
        Report memory r = _merge(a, b);
        (uint256 limits, uint256 notional) = _limits(r);
        if (limits != 0) {
            VAULT.setReportHold(HoldReason.REPORT_LIMIT, true);
            emit ReportHeld(r.number, keccak256(abi.encode(r)), limits);
            return;
        }
        _accept(r, false, notional);
    }

    function approveExceptional(bytes32 reportHash, uint64 fundingUntil)
        external
        override
        onlyAdmin
    {
        if (!_heldAsSent(reportHash)) revert NotHeld(reportHash);
        if (VAULT.holdReasons() & HoldReason.REPORT_LIMIT == 0) revert NotHeld(reportHash);
        uint64 readyAt = uint64(block.timestamp + P.EXCEPTIONAL_REPORT_DELAY);
        uint64 longest = readyAt + uint64(P.MAX_FUNDING_ALLOWANCE);
        if (fundingUntil > longest) revert AllowanceTooLong(longest);
        _o().approval = Approval(reportHash, readyAt, fundingUntil);
        emit ExceptionalReportApproved(_o().lastNumber + 1, reportHash, readyAt, fundingUntil);
    }

    function executeExceptional(Report calldata report) external override {
        _requireNotWindDown();
        Approval memory a = _o().approval;
        bytes32 reportHash = keccak256(abi.encode(report));
        if (a.reportHash == 0 || reportHash != a.reportHash || !_heldAsSent(reportHash)) {
            revert NotHeld(reportHash);
        }
        if (block.timestamp < a.readyAt) revert ExceptionalNotReady(a.readyAt);
        _checkForm(report);
        if (a.fundingUntil > _o().fundingAllowanceUntil) {
            _o().fundingAllowanceUntil = a.fundingUntil;
        }
        (,, uint256 notional) = VAULT.simulateReport(report);
        _accept(report, true, notional);
    }

    // ---------------------------------------------------------------- roles

    /// @dev The report the old reporter sent is dropped, so that it does not count again if the same
    /// address comes back, and an approval of it ends here.
    function setSecondReporter(address reporter) external override onlyTimelock24 {
        if (reporter == address(0)) revert IGedhoControl.ZeroAddress();
        if (VAULT.isOperator(reporter)) revert SameReporter();
        address old = _o().secondReporter;
        _o().secondReporter = reporter;
        delete _o().slots[1];
        delete _o().senders[1];
        _withdrawApproval();
        emit SecondReporterChanged(old, reporter);
    }

    // ---------------------------------------------------------------- views

    function secondReporter() external view override returns (address) {
        return _o().secondReporter;
    }

    function lastNumber() external view override returns (uint64) {
        return _o().lastNumber;
    }

    function lastTime() external view override returns (uint64) {
        return _o().lastTime;
    }

    function lastHour() external view override returns (uint64) {
        return _o().lastHour;
    }

    function fundingAllowanceUntil() external view override returns (uint64) {
        return _o().fundingAllowanceUntil;
    }

    function submitted(uint8 slot) external view override returns (Report memory report) {
        if (_o().slots[slot].length != 0) report = abi.decode(_o().slots[slot], (Report));
    }

    function fundingWindows() external view override returns (int256 day, int256 month) {
        uint64 hour = _lastHour();
        return (_window(hour, P.FUNDING_WINDOW_DAY), _window(hour, P.FUNDING_WINDOW_MONTH));
    }

    function limitsBroken(Report calldata report) external view override returns (uint256 limits) {
        (limits,) = _limits(report);
    }

    // ---------------------------------------------------------------- form

    /// @dev Slot 0 is any active operator, slot 1 the second reporter, never the same address.
    function _slotOf(address sender) private view returns (uint8) {
        bool operator = VAULT.isOperator(sender);
        bool second = sender == _o().secondReporter;
        if (operator && second) revert SameReporter();
        if (operator) return 0;
        if (second) return 1;
        revert NotReporter();
    }

    /// @dev The sender of the slot still has its role when the reports are compared.
    function _valid(uint8 slot) private view returns (bool) {
        address sender = _o().senders[slot];
        if (_o().slots[slot].length == 0) return false;
        if (slot == 1) return sender == _o().secondReporter && !VAULT.isOperator(sender);
        return sender != _o().secondReporter && VAULT.isOperator(sender);
    }

    /// @dev Number, time and fills that the report must have to be compared at all.
    function _checkForm(Report calldata r) private view {
        uint64 seededAt = VAULT.seededAt();
        if (seededAt == 0) revert WrongTime(0);
        if (r.number != _o().lastNumber + 1) revert WrongNumber(_o().lastNumber + 1);
        uint64 previous = _o().lastNumber == 0 ? seededAt : _o().lastTime;
        uint64 next = _lastHour() + uint64(P.ROUND_LENGTH);
        if (r.time <= previous || r.time > block.timestamp || r.time > next) {
            revert WrongTime(next);
        }
        if (r.kind == ReportKind.Hourly) {
            if (r.time != next) revert WrongTime(next);
        } else if (r.funding != 0 || r.time % P.ROUND_LENGTH == 0) {
            revert FundingOutsideHour();
        }
        _checkFills(r);
        if (r.liquidated && !_inForce(r.liquidationRoundId, previous, r.time)) {
            revert BadPriceRound(r.liquidationRoundId);
        }
    }

    /// @dev Every command that was issued by the time of the report and is not reported done, once:
    /// operator commands first, then those sent by the contract, each by id. Operator commands without
    /// an order are left out.
    function _checkFills(Report calldata r) private view {
        uint256 last;
        for (uint256 i; i < r.fills.length; ++i) {
            Fill calldata f = r.fills[i];
            Command memory c = VAULT.command(f.commandId);
            uint256 key = (c.sentByContract ? 1 << 255 : 0) | f.commandId;
            if (key <= last || !_due(c, r.time)) revert BadFill(f.commandId);
            last = key;
            if (f.size < c.filledSize || f.notional + P.REPORT_TOLERANCE_USDG < c.filledNotional) {
                revert BadFill(f.commandId);
            }
            if (f.size == c.filledSize && f.notional > c.filledNotional + P.REPORT_TOLERANCE_USDG) {
                revert BadFill(f.commandId);
            }
            if (f.done && !c.sentByContract && r.time < c.deadline && f.size < c.size) {
                revert BadFill(f.commandId);
            }
            if (f.size > c.filledSize && !_inForce(f.priceRoundId, c.issuedAt, r.time)) {
                revert BadPriceRound(f.priceRoundId);
            }
        }
        uint256[] memory open = VAULT.openCommands();
        for (uint256 j; j < open.length; ++j) {
            if (_due(VAULT.command(open[j]), r.time) && !_listed(r.fills, open[j])) {
                revert BadFill(open[j]);
            }
        }
    }

    function _due(Command memory c, uint64 time) private pure returns (bool) {
        if (c.finished || c.reported || c.issuedAt == 0 || c.issuedAt > time) return false;
        return c.sentByContract || c.size != 0;
    }

    function _listed(Fill[] calldata fills, uint256 commandId) private pure returns (bool) {
        for (uint256 i; i < fills.length; ++i) {
            if (fills[i].commandId == commandId) return true;
        }
        return false;
    }

    function _inForce(uint80 roundId, uint256 from, uint256 to) private view returns (bool) {
        return ChainlinkRounds.inForce(FEED, roundId, from, to);
    }

    function _matches(Report memory a, Report memory b) private view returns (bool) {
        if (
            a.kind != b.kind || a.number != b.number || a.time != b.time
                || a.liquidated != b.liquidated || a.liquidationRoundId != b.liquidationRoundId
                || a.fills.length != b.fills.length
        ) return false;
        if (
            !_near(a.funding, b.funding) || !_near(a.cash, b.cash)
                || !_nearU(a.depositsCredited, b.depositsCredited)
                || !_nearU(a.withdrawalsExecuted, b.withdrawalsExecuted)
                || !_nearU(a.liquidatedNotional, b.liquidatedNotional)
                || !_nearLot(a.shortSize, b.shortSize)
                || !_nearLot(a.liquidatedSize, b.liquidatedSize)
        ) return false;
        for (uint256 i; i < a.fills.length; ++i) {
            Fill memory x = a.fills[i];
            Fill memory y = b.fills[i];
            if (
                x.commandId != y.commandId || x.priceRoundId != y.priceRoundId || x.done != y.done
                    || !_nearLot(x.size, y.size) || !_nearU(x.notional, y.notional)
            ) return false;
        }
        return true;
    }

    /// @dev The values that favour nobody but the vault.
    function _merge(Report memory a, Report memory b) private view returns (Report memory r) {
        r = a;
        r.funding = SignedMath.min(a.funding, b.funding);
        r.cash = SignedMath.min(a.cash, b.cash);
        r.shortSize = Math.max(a.shortSize, b.shortSize);
        r.depositsCredited = Math.min(a.depositsCredited, b.depositsCredited);
        r.withdrawalsExecuted = Math.min(a.withdrawalsExecuted, b.withdrawalsExecuted);
        r.liquidatedSize = Math.max(a.liquidatedSize, b.liquidatedSize);
        r.liquidatedNotional = Math.max(a.liquidatedNotional, b.liquidatedNotional);
        for (uint256 i; i < r.fills.length; ++i) {
            (uint256 x, uint256 y) = (a.fills[i].notional, b.fills[i].notional);
            bool opens = VAULT.command(r.fills[i].commandId).opensShort;
            r.fills[i].notional = opens ? Math.min(x, y) : Math.max(x, y);
            r.fills[i].size = Math.min(a.fills[i].size, b.fills[i].size);
        }
    }

    /// @dev Any value of one reporter only makes the reports differ, never the comparison fail.
    function _near(int256 a, int256 b) private pure returns (bool) {
        unchecked {
            // The difference of two int256 always fits a uint256.
            uint256 difference = a >= b ? uint256(a) - uint256(b) : uint256(b) - uint256(a);
            return difference <= P.REPORT_TOLERANCE_USDG;
        }
    }

    function _nearU(uint256 a, uint256 b) private pure returns (bool) {
        return (a > b ? a - b : b - a) <= P.REPORT_TOLERANCE_USDG;
    }

    function _nearLot(uint256 a, uint256 b) private view returns (bool) {
        return (a > b ? a - b : b - a) <= LOT;
    }

    // ---------------------------------------------------------------- limits

    /// @dev One bit for each limit: 0 hour, 1 day, 2 month, 3 short, 4 fill price, 5 fill size, 6 cash,
    /// 7 forced closing that the books do not explain. All against the books after the report.
    function _limits(Report memory r) private view returns (uint256 bits, uint256 notional) {
        int256 shortSize;
        int256 cash;
        (shortSize, cash, notional) = VAULT.simulateReport(r);
        bits = _fundingBits(r, notional) | _fillBits(r);
        if (shortSize < 0) return (bits | 1 << 5, notional);

        bool believable;
        if (r.liquidated) {
            if (r.liquidatedSize == 0 || r.liquidatedSize.toInt256() > shortSize) {
                return (bits | 1 << 7, notional);
            }
            uint256 price = _price(r.liquidationRoundId);
            believable = ReportBooks.believable(
                cash, shortSize.toUint256(), price, SCALE, LIQUIDATION_MARGIN_BPS
            );
            if (believable) {
                // An account at Lighter is never worth less than nothing.
                int256 least = BookMath.valueDown(r.shortSize, price, SCALE)
                    * (10_000 - FILL_TOLERANCE_BPS).toInt256() / 10_000;
                if (r.cash < least) bits |= 1 << 7;
            } else if (!_priceFits(
                    r.liquidatedSize, r.liquidatedNotional, price, FILL_TOLERANCE_BPS
                )) {
                bits |= 1 << 7;
            }
            shortSize -= r.liquidatedSize.toInt256();
            cash -= r.liquidatedNotional.toInt256();
        }

        uint256 left = shortSize.toUint256();
        uint256 tolerance = Math.max(POSITION_TOLERANCE, left * P.POSITION_TOLERANCE_BPS / 10_000);
        if (SignedMath.abs(r.shortSize.toInt256() - shortSize) > tolerance) bits |= 1 << 3;

        tolerance =
            Math.max(P.CASH_TOLERANCE_MIN, _cashBase(notional) * P.CASH_TOLERANCE_BPS / 10_000);
        int256 difference = r.cash - cash;
        if (
            difference > tolerance.toInt256() || (!believable && -difference > tolerance.toInt256())
        ) {
            bits |= 1 << 6;
        }
    }

    /// @dev Funding over the value of the short: of this hour, and of the last day and month with it.
    function _fundingBits(Report memory r, uint256 notional) private view returns (uint256 bits) {
        if (r.kind != ReportKind.Hourly) return 0;
        if (notional == 0) return r.funding == 0 ? 0 : 1;
        if (SignedMath.abs(r.funding) * 1e18 > FUNDING_LIMIT_HOUR * notional) bits = 1;
        if (r.time <= _o().fundingAllowanceUntil) return bits;
        int256 rate = _rate(r.funding, notional);
        uint64 hour = _lastHour();
        int256 day = _window(hour, P.FUNDING_WINDOW_DAY - 1) + rate;
        int256 month = _window(hour, P.FUNDING_WINDOW_MONTH - 1) + rate;
        if (SignedMath.abs(day) > FUNDING_LIMIT_DAY) bits |= 1 << 1;
        if (SignedMath.abs(month) > FUNDING_LIMIT_MONTH) bits |= 1 << 2;
    }

    /// @dev Price of what each fill added, against Chainlink in its round, and its size.
    function _fillBits(Report memory r) private view returns (uint256 bits) {
        for (uint256 i; i < r.fills.length; ++i) {
            Fill memory f = r.fills[i];
            Command memory c = VAULT.command(f.commandId);
            (uint256 size, uint256 notional) = ReportBooks.added(c, f);
            if (size > 0) {
                uint256 bps = c.sentByContract ? CONTRACT_ORDER_TOLERANCE_BPS : FILL_TOLERANCE_BPS;
                if (!_priceFits(size, notional, _price(f.priceRoundId), bps)) bits |= 1 << 4;
            }
            if (f.size > c.size && !ReportBooks.closesAll(c.kind)) bits |= 1 << 5;
        }
    }

    function _priceFits(uint256 size, uint256 notional, uint256 price, uint256 bps)
        private
        view
        returns (bool)
    {
        uint256 fair = Math.mulDiv(size, price, SCALE);
        uint256 tolerance = Math.max(fair * bps / 10_000, P.FILL_NOTIONAL_SLACK);
        return SignedMath.abs(notional.toInt256() - fair.toInt256()) <= tolerance;
    }

    /// @dev Without a short the cash is compared with two thirds of the value of the vault.
    function _cashBase(uint256 notional) private view returns (uint256) {
        if (notional != 0) return notional;
        int256 nav = VAULT.nav();
        return nav > 0 ? nav.toUint256() * 2 / 3 : 0;
    }

    function _price(uint80 roundId) private view returns (uint256) {
        (int256 answer,) = ChainlinkRounds.round(FEED, roundId);
        return answer.toUint256();
    }

    // ---------------------------------------------------------------- acceptance

    function _accept(Report memory r, bool exceptional, uint256 notional) private {
        if (r.kind == ReportKind.Hourly) {
            _o().sums[_ring(r.time)] = _o().sums[_ring(_lastHour())] + _rate(r.funding, notional);
            _o().lastHour = r.time;
            uint64 allowance = _o().fundingAllowanceUntil;
            // When the allowance ends, the windows start again.
            if (r.time <= allowance && r.time + P.ROUND_LENGTH > allowance) {
                _o().windowStart = r.time;
            }
        }
        _o().lastNumber = r.number;
        _o().lastTime = r.time;
        if (exceptional) _o().windowStart = _lastHour();
        delete _o().slots;
        delete _o().senders;
        delete _o().approval;
        emit ReportAccepted(r.number, r.time, keccak256(abi.encode(r)));
        VAULT.applyReport(r, exceptional);
    }

    /// @dev Both slots hold exactly this report, from reporters that still have their role.
    function _heldAsSent(bytes32 reportHash) private view returns (bool) {
        return _valid(0) && _valid(1) && keccak256(_o().slots[0]) == reportHash
            && keccak256(_o().slots[1]) == reportHash;
    }

    function _withdrawApproval() private {
        bytes32 reportHash = _o().approval.reportHash;
        if (reportHash == 0) return;
        delete _o().approval;
        emit ExceptionalReportWithdrawn(_o().lastNumber + 1, reportHash);
    }

    function _requireNotWindDown() private view {
        VAULT.baseStatus().requireNotWindDown();
    }

    // ---------------------------------------------------------------- funding windows

    /// @dev The last hourly report, the hour of the seed before the first one.
    function _o() internal pure returns (OracleState storage s) {
        assembly ("memory-safe") {
            s.slot := ORACLE_STORAGE
        }
    }

    function _lastHour() private view returns (uint64) {
        uint64 hour = _o().lastHour;
        return hour != 0 ? hour : _seedHour();
    }

    /// @dev Sum of the rates of the `hours_` hours up to `hour`, none before the windows start.
    function _window(uint64 hour, uint256 hours_) private view returns (int256) {
        uint256 start = Math.max(_o().windowStart, _seedHour());
        uint256 from =
            hour >= start + hours_ * P.ROUND_LENGTH ? hour - hours_ * P.ROUND_LENGTH : start;
        return _o().sums[_ring(hour)] - _o().sums[_ring(from)];
    }

    /// @dev Nothing was reported before the hour of the seed.
    function _seedHour() private view returns (uint64) {
        return uint64(VAULT.seededAt() / P.ROUND_LENGTH * P.ROUND_LENGTH);
    }

    function _ring(uint256 hour) private pure returns (uint256) {
        return hour / P.ROUND_LENGTH % P.FUNDING_RING;
    }

    function _rate(int256 funding, uint256 notional) private pure returns (int256) {
        return notional == 0 ? int256(0) : BookMath.mulDivFloor(funding, 1e18, notional);
    }
}
