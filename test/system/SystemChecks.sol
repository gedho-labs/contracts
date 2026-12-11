// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {SystemHandler} from "./SystemHandler.sol";
import {SystemSetup} from "./SystemSetup.sol";
import {SystemWorld} from "./SystemWorld.sol";

/// @notice The rules that hold after anything people, the operator, the reporters and the market do,
/// checked on the contracts as deployed.
abstract contract SystemChecks is SystemSetup {
    SystemHandler internal handler;
    address internal stranger = makeAddr("gedho.stranger");

    function setUp() public virtual override {
        super.setUp();
        address[] memory users = new address[](3);
        (users[0], users[1], users[2]) =
        (makeAddr("gedho.alice"), makeAddr("gedho.bob"), makeAddr("gedho.erin"));
        handler = new SystemHandler(_parts(), users);
        handler.start();
    }

    function _parts() internal view returns (SystemWorld.Parts memory) {
        return SystemWorld.Parts({
            vault: vault,
            oracle: oracle,
            queue: queue,
            series: series,
            lighter: lighter,
            feed: feed,
            pool: pool,
            usdg: usdg,
            asset: asset,
            operator: operator,
            reporter: reporter,
            admin: admin,
            timelock24: address(timelock24)
        });
    }

    /// @dev Every rule below, and no failure or drop of the price that no rule explains.
    function _checkAll() internal {
        _everyFailureHasARule();
        _roundsAndSettlementsKeepThePrice();
        _asManyFixAsYield();
        _lockedSharesCoverThePacks();
        _fixAndYieldMakeThePack();
        _boxCoversTheYield();
        _noBoxIsNegative();
        _vaultHoldsItsCash();
        _assetFollowsTheShort();
        _priceMovesOnlyTheGap();
        _onlyOwnersGetMoney();
        _roundingFavoursTheVault();
        _feeIsCountedOnce();
    }

    // ---------------------------------------------------------------- the random order itself

    function _everyFailureHasARule() internal view {
        assertEq(handler.failures(), 0, string(abi.encode(handler.lastFailedAction())));
    }

    /// @dev Rounds never lower the price of a share, and a settlement lowers it only by the fee.
    function _roundsAndSettlementsKeepThePrice() internal view {
        assertEq(handler.priceDrops(), 0, string(abi.encode(handler.lastDrop())));
    }

    // ---------------------------------------------------------------- series

    /// @dev As many Fix as Yield while a series runs.
    function _asManyFixAsYield() internal view {
        uint256 id = series.currentSeries();
        if (id == 0) return;
        Series memory s = series.seriesInfo(id);
        if (s.settled) return;
        assertEq(ISeriesToken(s.fix).totalSupply(), s.packs);
        assertEq(ISeriesToken(s.yield).totalSupply(), s.packs);
    }

    /// @dev The locked FV covers every pack until the settlement.
    function _lockedSharesCoverThePacks() internal view {
        uint256 id = series.currentSeries();
        if (id == 0) return;
        Series memory s = series.seriesInfo(id);
        if (s.settled) return;
        assertGe(s.lockedShares * 1e18, s.sharesPerPack * s.packs);
    }

    /// @dev Fix and Yield add up to the pack and are never negative, for every series.
    function _fixAndYieldMakeThePack() internal view {
        for (uint256 id = series.currentSeries(); id > 0; --id) {
            (uint256 pack, uint256 fix, uint256 yield) = series.packValues(id);
            assertEq(fix + yield, pack, "pack");
            assertLe(yield, pack, "Yield above the pack");
        }
    }

    /// @dev The box pays the Yield of the running series.
    function _boxCoversTheYield() internal view {
        uint256 id = series.currentSeries();
        if (id == 0) return;
        Series memory s = series.seriesInfo(id);
        if (s.settled) return;
        (,, uint256 yield) = series.packValues(id);
        Book memory b = vault.book();
        int256 box = int256(b.boxCash) + b.boxReceivable;
        assertGe(box * 1e18 + 1e18, int256(yield * s.packs / P.SHARE_PRICE_SCALE * 1e18));
    }

    // ---------------------------------------------------------------- the vault

    /// @dev The box of no book is negative.
    function _noBoxIsNegative() internal view {
        (Book memory entry, Book memory leaving) = vault.roundBooks();
        Book[3] memory books = [vault.book(), entry, leaving];
        for (uint256 i; i < 3; ++i) {
            assertGe(int256(books[i].boxCash) + books[i].boxReceivable, 0);
        }
    }

    /// @dev The vault holds at least the USDG and asset its books count.
    function _vaultHoldsItsCash() internal view {
        Book memory b = vault.book();
        (Book memory x, Book memory y) = vault.roundBooks();
        (uint256 fee,,) = vault.fees();
        uint256 cash = b.capitalCash + x.capitalCash + y.capitalCash + fee;
        assertGe(usdg.balanceOf(address(vault)), cash + b.boxCash + x.boxCash + y.boxCash);
        assertGe(asset.balanceOf(address(vault)), b.asset + x.asset + y.asset);
    }

    /// @dev Asset and short stay within the tolerance when nothing is open.
    function _assetFollowsTheShort() internal view {
        if (vault.status() != Status.Normal || vault.openCommands().length != 0) return;
        Book memory b = vault.book();
        uint256 gap = b.asset > b.shortSize ? b.asset - b.shortSize : b.shortSize - b.asset;
        uint256 tolerance = b.asset * P.POSITION_TOLERANCE_BPS / 10_000;
        if (tolerance < market.terms().positionTolerance) {
            tolerance = market.terms().positionTolerance;
        }
        assertLe(gap, tolerance);
    }

    /// @dev Other prices change the value only by the gap of asset and short.
    function _priceMovesOnlyTheGap() internal {
        Book memory b = vault.book();
        uint256 gap = b.asset > b.shortSize ? b.asset - b.shortSize : b.shortSize - b.asset;
        (, int256 now_,,,) = feed.latestRoundData();
        int256 nav = vault.nav();
        uint256 snapshot = vm.snapshotState();
        int256[3] memory prices = [now_ / 2, now_ * 2, now_ + 1];
        for (uint256 i; i < prices.length; ++i) {
            feed.push(prices[i]);
            int256 moved = prices[i] > now_ ? prices[i] - now_ : now_ - prices[i];
            uint256 most = gap * uint256(moved) / market.valueScale() + 2;
            assertApproxEqAbs(vault.nav(), nav, most);
        }
        vm.revertToState(snapshot);
    }

    /// @dev Nobody but owners of claims gets money. The seed stays locked.
    function _onlyOwnersGetMoney() internal view {
        address[7] memory others = [
            admin,
            guardian,
            stranger,
            address(operator),
            address(reporter),
            address(handler),
            address(timelock24)
        ];
        for (uint256 i; i < others.length; ++i) {
            assertEq(usdg.balanceOf(others[i]), 0, "USDG");
            assertEq(asset.balanceOf(others[i]), 0, "asset");
            assertEq(vault.balanceOf(others[i]), 0, "FV");
        }
        assertEq(vault.balanceOf(P.DEAD), 20e18, "seed");
    }

    /// @dev What users receive is rounded down, what they pay is rounded up.
    function _roundingFavoursTheVault() internal view {
        assertEq(handler.roundingGains(), 0, string(abi.encode(handler.lastRoundingGain())));
    }

    /// @dev Every fee charged is in the vault, still at Lighter, or sent to the treasury, and the
    /// peak never falls.
    function _feeIsCountedOnce() internal view {
        (uint256 cash, uint256 receivable,) = vault.fees();
        assertEq(handler.feesCharged(), cash + receivable + handler.feesSent(), "fee");
        assertEq(usdg.balanceOf(treasury), handler.feesSent(), "treasury");
        assertEq(handler.peakDrops(), 0, "peak");
    }
}
