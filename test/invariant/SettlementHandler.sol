// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {SeriesHarness, StandInOracle} from "../series/SeriesHarness.sol";
import {IVaultHarness} from "../vault/VaultHarness.sol";
import {VaultHandler} from "./VaultHandler.sol";

/// @notice Random life of a vault with its series, from the opening to the last claim.
contract SettlementHandler is VaultHandler {
    SeriesHarness internal immutable SERIES;
    StandInOracle internal immutable ORACLE;

    address[] public owners;
    /// @dev Splits and merges of each series.
    mapping(uint256 seriesId => uint256) public steps;
    /// @dev Paid to the owners of Yield and Fix of each series.
    mapping(uint256 seriesId => uint256) public usdgPaid;
    mapping(uint256 seriesId => uint256) public sharesPaid;
    mapping(uint256 seriesId => uint256) public claims;
    /// @dev Protocol fee charged since the start, and sent to the treasury.
    uint256 public feeCharged;
    uint256 public feeSent;

    /// @dev Before a settlement.
    struct Before {
        int256 nav;
        uint256 supply;
        uint256 price;
        uint256 pack;
        uint256 fix;
        uint256 yield;
        int256 index;
        int256 peak;
        uint256 fees;
        Book book;
    }

    constructor(
        IVaultHarness vault,
        MockLighter lighter,
        MockOracle feed,
        MockToken usdg,
        MockToken asset,
        uint32 startPrice,
        SeriesHarness series,
        StandInOracle oracle,
        address[] memory owners_
    ) VaultHandler(vault, lighter, feed, usdg, asset, startPrice) {
        (SERIES, ORACLE, owners) = (series, oracle, owners_);
    }

    function ownerCount() external view returns (uint256) {
        return owners.length;
    }

    // ---------------------------------------------------------------- packs

    function split(uint256 seed, uint256 packs) external counted("split") {
        address owner = _owner(seed);
        Series memory s = _current();
        uint256 most = VAULT.balanceOf(owner) * 1e18 / s.sharesPerPack;
        if (most < 2 || vm.getBlockTimestamp() >= s.maturity) return;
        vm.prank(owner);
        SERIES.split(_amount(packs, most - 1), owner);
        ++steps[SERIES.currentSeries()];
        ++done["done split"];
    }

    function merge(uint256 seed, uint256 packs) external counted("merge") {
        address owner = _owner(seed);
        Series memory s = _current();
        uint256 fix = ISeriesToken(s.fix).balanceOf(owner);
        uint256 yield = ISeriesToken(s.yield).balanceOf(owner);
        uint256 most = fix < yield ? fix : yield;
        if (s.settled || most == 0) return;
        vm.prank(owner);
        SERIES.merge(_amount(packs, most), owner);
        ++steps[SERIES.currentSeries()];
        ++done["done merge"];
    }

    function moveToken(uint256 from, uint256 to, bool fix, uint256 amount)
        external
        counted("move")
    {
        Series memory s = _current();
        IERC20 token = IERC20(fix ? s.fix : s.yield);
        address owner = _owner(from);
        amount = bound(amount, 0, token.balanceOf(owner));
        vm.prank(owner);
        token.transfer(_owner(to), amount);
    }

    // ---------------------------------------------------------------- loss

    /// @dev A loss that only the capital bears, at most a twentieth of the vault.
    function lose(uint256 amount) external counted("loss") {
        int256 nav = VAULT.nav();
        if (nav <= 0) return;
        _lose(bound(amount, 0, uint256(nav) / 20));
        ++done["done loss"];
    }

    /// @dev Funding, and then a loss that leaves about as much as Yield can claim, or nothing. Only
    /// every second time, so that many lives go on.
    function loseNearlyAll(uint256 left, bool nothing) external counted("large loss") {
        if (++done["asked large loss"] % 2 != 0) return;
        this.fund(2e8);
        int256 nav = VAULT.nav();
        int256 gain = VAULT.fundingIndex() - _current().indexAtOpen;
        if (nav <= 0 || gain <= 0) return;
        uint256 claim = uint256(gain) * VAULT.effectiveSupply() / P.SHARE_PRICE_SCALE;
        int256 to = nothing ? -int256(bound(left, 0, 10e6)) : int256(bound(left, 1, 2 * claim + 1));
        if (to >= nav) return;
        _lose(uint256(nav - to));
        ++done["done large loss"];
    }

    function _lose(uint256 amount) private {
        LIGHTER.takeCash(ACCOUNT, amount);
        Book memory b = VAULT.book();
        b.adjustment -= int256(amount);
        VAULT.setBook(b);
    }

    // ---------------------------------------------------------------- settlement

    function waitForTheEnd() external counted("wait") {
        uint64 maturity = _current().maturity;
        if (vm.getBlockTimestamp() < maturity) vm.warp(maturity);
    }

    /// @dev Sometimes too early, and sometimes Lighter refuses to take a request.
    function settle(bool refused, bool noShort, bool wait) external counted("settle") {
        Series memory s = _current();
        if (wait && vm.getBlockTimestamp() < s.maturity) vm.warp(s.maturity);
        uint256 time = vm.getBlockTimestamp();
        ORACLE.setLastHour(uint64(time - time % P.ROUND_LENGTH));
        bytes4 reason;
        if (s.settled) reason = IGedhoSeries.AlreadySettled.selector;
        else if (time < s.maturity) reason = IGedhoSeries.SeriesNotMatured.selector;
        if (reason != 0) {
            try SERIES.settle() {
                revert("settlement was not refused");
            } catch (bytes memory why) {
                require(bytes4(why) == reason, "settlement");
            }
            return;
        }

        VAULT.setBaseStatus(noShort ? Status.NoShort : Status.Normal);
        Before memory b = _before();
        if (refused) {
            vm.mockCallRevert(
                address(LIGHTER), abi.encodeWithSelector(IZkLighter.withdraw.selector), "refused"
            );
        }
        SERIES.settle();
        if (refused) vm.clearMockedCalls();
        VAULT.setBaseStatus(Status.Normal);
        _checkSettlement(b, s);
        lowestIndex = VAULT.fundingIndex();
        _countSettlement(b);
    }

    function _before() private view returns (Before memory b) {
        (b.nav, b.supply, b.price) = (VAULT.nav(), VAULT.effectiveSupply(), VAULT.sharePrice());
        (b.pack, b.fix, b.yield) = SERIES.packValues(SERIES.currentSeries());
        b.index = VAULT.fundingIndex();
        (b.fees, b.peak) = _fees();
        b.book = VAULT.book();
    }

    /// @return total In the vault and at Lighter.
    function _fees() private view returns (uint256 total, int256 peak) {
        (uint256 cash, uint256 receivable, int256 peak_) = VAULT.fees();
        return (cash + receivable, peak_);
    }

    /// @dev The fee is charged first; the Yield, the burn and Fix follow from what is left.
    function _checkSettlement(Before memory b, Series memory old) private {
        Series memory s = _current();
        uint256 fee = _checkFee(b, old);
        // The capital never pays: the Yield only moves capital in the vault to Lighter.
        Book memory after_ = VAULT.book();
        require(after_.adjustment == b.book.adjustment, "C");
        require(
            after_.collateral + int256(after_.capitalCash)
                == b.book.collateral + int256(b.book.capitalCash),
            "D and M"
        );
        require(b.fix + b.yield == b.pack && b.yield <= b.pack, "parts of a pack");
        // The box always has enough. Yield pays the part of the fee of the shares in packs, no more.
        uint256 claim = b.yield * old.packs / 1e30;
        require(s.yieldUsdg <= claim, "Yield");
        require(s.yieldUsdg + fee * old.lockedShares / b.supply + 1 >= claim, "Yield paid too much");
        if (fee == 0) require(s.yieldUsdg == claim, "Yield without a fee");
        require(s.packsAtSettlement == old.packs, "packs");

        uint256 burned = old.lockedShares - s.fixShares;
        uint256 supply = VAULT.effectiveSupply();
        require(supply == b.supply - burned, "supply");
        int256 navAfterFee = b.nav - int256(fee);
        require(VAULT.nav() == navAfterFee - int256(s.yieldUsdg), "value");
        if (navAfterFee <= 0) {
            require(s.yieldUsdg == 0 && burned == 0, "nothing to pay from");
            return;
        }
        // After the fee, the price does not fall, and rises by less than one burned unit.
        uint256 value = uint256(VAULT.nav());
        require(value * b.supply >= uint256(navAfterFee) * supply, "price fell");
        if (burned != 0) {
            require(value * b.supply < uint256(navAfterFee) * (supply + 1), "price rose");
        }

        // Fix gets what it had before the fee, up to a unit of USDG for the rounding of the Yield.
        uint256 fix = s.fixShares * VAULT.sharePrice() / 1e18;
        uint256 promised = b.fix * old.packs / 1e18;
        uint256 tolerance = (old.packs + old.lockedShares + b.price) / 1e18 + 4 + 1e12;
        require(fix + tolerance >= promised && fix <= promised + tolerance, "Fix lost its value");
    }

    /// @dev The fee of the series, at most its share of the rise above the peak. The peak never falls.
    function _checkFee(Before memory b, Series memory old) private returns (uint256 fee) {
        (uint256 fees, int256 peak) = _fees();
        fee = fees - b.fees;
        feeCharged += fee;
        require(peak >= b.peak, "the peak fell");
        int256 floor = old.indexAtOpen > b.peak ? old.indexAtOpen : b.peak;
        if (b.index <= floor) {
            require(fee == 0, "fee below the peak");
        } else {
            require(fee * 1e48 <= uint256(b.index - floor) * old.feeRate * b.supply, "fee too high");
        }
        if (fee != 0) ++done["done fee"];
    }

    function sendFee() external counted("send fee") {
        uint256 amount = VAULT.sendFee();
        feeSent += amount;
        if (amount != 0) ++done["done send fee"];
    }

    function _countSettlement(Before memory b) private {
        Series memory s = _current();
        ++done["done settlement"];
        if (s.yieldUsdg == 0) ++done["no Yield"];
        if (s.yieldUsdgFunded < s.yieldUsdg) ++done["waiting Yield"];
        if (b.pack != 0 && b.yield == b.pack) ++done["no Fix"];
        if (b.nav <= 0) ++done["no value"];
    }

    function openNext() external counted("open") {
        Series memory s = _current();
        if (!s.settled || VAULT.sharePrice() < 1e12) return;
        uint256 time = vm.getBlockTimestamp();
        ORACLE.setLastHour(uint64(time - time % P.ROUND_LENGTH));
        VAULT.setReadyForSeries(true);
        try SERIES.openSeries() {
            require(s.yieldUsdgFunded == s.yieldUsdg, "opened too early");
            ++done["done open"];
        } catch (bytes memory why) {
            require(bytes4(why) == IGedhoSeries.SeriesActive.selector, "open");
            require(s.yieldUsdgFunded < s.yieldUsdg, "nothing to wait for");
            VAULT.setReadyForSeries(false);
        }
    }

    // ---------------------------------------------------------------- claims

    function redeemYield(uint256 seed, uint256 id, uint256 amount) external counted("yield") {
        id = bound(id, 1, SERIES.currentSeries());
        address owner = _owner(seed);
        Series memory s = SERIES.seriesInfo(id);
        uint256 most = ISeriesToken(s.yield).balanceOf(owner);
        if (!s.settled || most == 0) return;
        amount = _amount(amount, most);
        vm.prank(owner);
        try SERIES.redeemYield(id, amount, owner) returns (uint256 usdg) {
            require(s.yieldUsdgFunded == s.yieldUsdg, "paid too early");
            require(usdg == s.yieldUsdg * amount / s.packsAtSettlement, "USDG");
            usdgPaid[id] += usdg;
            ++claims[id];
            ++done["paid Yield"];
        } catch (bytes memory why) {
            require(bytes4(why) == IGedhoSeries.YieldNotFunded.selector, "claim of Yield");
            require(s.yieldUsdgFunded < s.yieldUsdg, "nothing to wait for");
            ++done["refused Yield"];
        }
    }

    function redeemFix(uint256 seed, uint256 id, uint256 amount) external counted("fix") {
        id = bound(id, 1, SERIES.currentSeries());
        address owner = _owner(seed);
        Series memory s = SERIES.seriesInfo(id);
        uint256 most = ISeriesToken(s.fix).balanceOf(owner);
        if (!s.settled || most == 0) return;
        amount = _amount(amount, most);
        vm.prank(owner);
        uint256 shares = SERIES.redeemFix(id, amount, owner);
        require(shares == s.fixShares * amount / s.packsAtSettlement, "shares");
        sharesPaid[id] += shares;
        ++claims[id];
        ++done["paid Fix"];
    }

    // ---------------------------------------------------------------- helpers

    function _current() private view returns (Series memory) {
        return SERIES.seriesInfo(SERIES.currentSeries());
    }

    function _owner(uint256 seed) private view returns (address) {
        return owners[seed % owners.length];
    }

    /// @dev One step in four is tiny, where rounding matters most.
    function _amount(uint256 seed, uint256 most) private pure returns (uint256) {
        uint256 limit = seed % 4 == 0 && most > 100 ? 100 : most;
        // Seeds are often small. Their hash is not.
        return
            seed == type(uint256).max ? most : bound(uint256(keccak256(abi.encode(seed))), 1, limit);
    }
}
