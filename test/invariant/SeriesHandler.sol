// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Book, Series, Status} from "../../src/types/GedhoTypes.sol";
import {SeriesHarness, StandInOracle} from "../series/SeriesHarness.sol";
import {IVaultHarness} from "../vault/VaultHarness.sol";

/// @notice Random life of several series: packs, transfers between owners, gifts, prices and statuses.
contract SeriesHandler is CommonBase, StdCheats, StdUtils {
    IVaultHarness internal immutable VAULT;
    SeriesHarness internal immutable SERIES;
    StandInOracle internal immutable ORACLE;

    address[] public owners;
    /// @dev Splits and merges of each series.
    mapping(uint256 seriesId => uint256) public steps;
    /// @dev Locked shares of a series when it was settled.
    mapping(uint256 seriesId => uint256) public lockedAtSettlement;
    /// @dev FV that owners sent to the series without a split.
    uint256 public gifts;
    mapping(bytes32 action => uint256) public done;

    constructor(
        IVaultHarness vault,
        SeriesHarness series,
        StandInOracle oracle,
        address[] memory owners_
    ) {
        (VAULT, SERIES, ORACLE, owners) = (vault, series, oracle, owners_);
    }

    function ownerCount() external view returns (uint256) {
        return owners.length;
    }

    // ---------------------------------------------------------------- packs

    function split(uint256 seed, uint256 toSeed, uint256 packs) external {
        address owner = _owner(seed);
        Series memory s = _current();
        uint256 most = VAULT.balanceOf(owner) * 1e18 / s.sharesPerPack;
        if (most < 2) return;
        packs = _amount(packs, most - 1);

        bytes memory refusal;
        if (vm.getBlockTimestamp() >= s.maturity) {
            refusal = abi.encodeWithSelector(IGedhoSeries.SeriesMatured.selector);
        } else if (VAULT.baseStatus() == Status.WindDown) {
            refusal = abi.encodeWithSelector(IGedhoSeries.StatusForbids.selector, Status.WindDown);
        }
        vm.prank(owner);
        try SERIES.split(packs, _owner(toSeed)) returns (uint256 locked) {
            require(refusal.length == 0, "split was not refused");
            uint256 exact = s.sharesPerPack * packs;
            require(locked * 1e18 >= exact && locked * 1e18 < exact + 1e18, "locked");
            _count("split");
        } catch (bytes memory reason) {
            require(keccak256(reason) == keccak256(refusal), "split failed");
            ++done["refused split"];
        }
    }

    /// @dev Only a settlement may stop it.
    function merge(uint256 seed, uint256 toSeed, uint256 packs) external {
        address owner = _owner(seed);
        Series memory s = _current();
        uint256 most =
            _min(ISeriesToken(s.fix).balanceOf(owner), ISeriesToken(s.yield).balanceOf(owner));
        if (most == 0) return;
        packs = _amount(packs, most);

        vm.prank(owner);
        try SERIES.merge(packs, _owner(toSeed)) returns (uint256 returned) {
            require(!s.settled, "merge was not refused");
            uint256 exact = s.sharesPerPack * packs;
            require(returned * 1e18 <= exact && returned * 1e18 + 1e18 > exact, "returned");
            _count("merge");
            if (vm.getBlockTimestamp() >= s.maturity) ++done["merge after the end"];
        } catch (bytes memory reason) {
            require(s.settled && bytes4(reason) == IGedhoSeries.AlreadySettled.selector, "merge");
            ++done["refused merge"];
        }
    }

    function _count(bytes32 action) private {
        ++steps[SERIES.currentSeries()];
        ++done[action];
    }

    // ---------------------------------------------------------------- owners

    function moveShares(uint256 from, uint256 to, uint256 amount) external {
        _move(IERC20(address(VAULT)), _owner(from), _owner(to), amount);
    }

    function moveFix(uint256 from, uint256 to, uint256 amount) external {
        _move(IERC20(_current().fix), _owner(from), _owner(to), amount);
    }

    function moveYield(uint256 from, uint256 to, uint256 amount) external {
        _move(IERC20(_current().yield), _owner(from), _owner(to), amount);
    }

    /// @dev Small, so that owners keep most of theirs.
    function give(uint256 from, uint8 kind, uint256 amount) external {
        Series memory s = _current();
        address token = kind % 3 == 0 ? address(VAULT) : kind % 3 == 1 ? s.fix : s.yield;
        amount = _move(IERC20(token), _owner(from), address(SERIES), bound(amount, 0, 1e15));
        if (token == address(VAULT)) gifts += amount;
        ++done["gift"];
    }

    function _move(IERC20 token, address from, address to, uint256 amount)
        private
        returns (uint256 moved)
    {
        moved = bound(amount, 0, token.balanceOf(from));
        vm.prank(from);
        token.transfer(to, moved);
        ++done["move"];
    }

    // ---------------------------------------------------------------- vault

    /// @dev A price with many digits, so that packs are not a whole number of shares.
    function movePrice(uint256 value) external {
        uint256 supply = VAULT.effectiveSupply();
        Book memory b;
        b.capitalCash = bound(value, supply / 3, supply * 3) / 1e12;
        VAULT.setBook(b);
        ++done["price"];
    }

    function moveIndex(int256 index) external {
        VAULT.setFundingIndex(bound(index, -1e18, 1e18));
    }

    /// @dev A wind-down never ends, so it only comes the third time.
    function changeStatus(uint8 status, bool held) external {
        if (VAULT.baseStatus() == Status.WindDown) return;
        Status to = Status(bound(status, 0, uint256(type(Status).max)));
        if (to == Status.Held) to = Status.Normal;
        if (to == Status.WindDown && ++done["asked wind-down"] < 3) return;
        VAULT.setBaseStatus(to);
        VAULT.setHeld(held);
        ++done["status"];
    }

    function wait(uint256 time) external {
        vm.warp(vm.getBlockTimestamp() + bound(time, 1, 15 days));
    }

    /// @dev Settles a series after its end, and opens the next one when it is asked again.
    function nextSeries() external {
        Series memory s = _current();
        uint256 time = vm.getBlockTimestamp();
        if (VAULT.baseStatus() == Status.WindDown || time < s.maturity) return;
        VAULT.setBaseStatus(Status.Normal);
        VAULT.setHeld(false);
        ORACLE.setLastHour(uint64(time - time % P.ROUND_LENGTH));
        if (!s.settled) {
            SERIES.settle();
            lockedAtSettlement[SERIES.currentSeries()] = s.lockedShares;
            ++done["settlement"];
            return;
        }
        VAULT.setReadyForSeries(true);
        SERIES.openSeries();
        ++done["series"];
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
        return bound(seed, 1, seed % 4 == 0 ? _min(most, 100) : most);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
