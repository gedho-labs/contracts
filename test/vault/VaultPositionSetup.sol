// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Book, Command, Fill, Report, ReportKind, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {StandInSeries} from "./StandInSeries.sol";
import {VaultEntrySetup} from "./VaultEntrySetup.sol";

/// @notice A vault worth 10,000 USD at 2x, the asset at 1,600 USD, an operator, and the price of Chainlink
/// and the pool are the real ones.
abstract contract VaultPositionSetup is VaultEntrySetup {
    address internal operator = makeAddr("gedho.operator");
    address internal oracle = makeAddr("gedho.oracle");
    StandInSeries internal series;

    function setUp() public override {
        super.setUp();
        vault.useRealPrice();
        vault.useRealRules();
        vault.forceOperator(operator, true);
        usdg.mint(address(pool), 1e15);
        asset.mint(address(pool), 1e30);
    }

    function _addresses() internal override returns (VaultAddresses memory a) {
        a = super._addresses();
        if (address(series) == address(0)) series = new StandInSeries();
        a.series = address(series);
        a.oracle = oracle;
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Chainlink and the pool move to `usd`, and the average of the pool follows.
    function _move(uint256 usd) internal {
        pool.setPrice(usd * 1e8);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        _setPrice(uint32(usd * 100));
    }

    function _adjust() internal returns (uint256 id) {
        vm.prank(operator);
        return vault.startAdjustment();
    }

    function _align() internal returns (uint256 id) {
        vm.prank(operator);
        return vault.startAlign();
    }

    function _prepare() internal returns (uint256 ticketId) {
        vm.prank(operator);
        return vault.prepareReset();
    }

    function _reset() internal returns (uint256 id) {
        vm.prank(operator);
        return vault.startReset();
    }

    function _reopen() internal returns (uint256 id) {
        vm.prank(operator);
        return vault.startReopen();
    }

    /// @dev What the reporters tell about one command, the Chainlink round of now as its price.
    function _fill(uint256 commandId, uint256 size, uint256 notional, bool done) internal {
        Report memory r;
        r.kind = ReportKind.Execution;
        r.number = 1;
        r.time = uint64(vm.getBlockTimestamp());
        (uint80 round,,,,) = feed.latestRoundData();
        r.fills = new Fill[](1);
        r.fills[0] = Fill(commandId, size, notional, round, done);
        vm.prank(oracle);
        vault.applyReport(r, false);
    }

    /// @dev The whole command is filled at the price of Chainlink, and its asset traded at the pool.
    function _complete(uint256 id) internal {
        Command memory c = vault.command(id);
        uint256 price = _chainlink();
        if (c.assetLimit != 0) {
            vm.prank(operator);
            // Less than the limit when it buys, because the pool takes its fee from what it gives.
            vault.swapForCommand(
                id, c.sellsAsset ? c.assetLimit : Math.mulDiv(c.assetLimit, price, scale), 0
            );
        }
        _fill(id, c.size, Math.mulDiv(c.size, price, scale), true);
    }

    function _chainlink() internal view returns (uint256 price) {
        (, int256 answer,,,) = feed.latestRoundData();
        return uint256(answer);
    }

    function _book() internal view returns (Book memory) {
        return vault.book();
    }

    /// @dev Without a short and without an asset, the capital in the vault.
    function _withoutShort(uint256 capital) internal {
        Book memory b;
        b.capitalCash = capital;
        b.collateral = int256(10_000e6 - capital);
        vault.setBook(b);
        deal(address(usdg), address(vault), capital);
        deal(address(asset), address(vault), 0);
        vault.setBaseStatus(Status.NoShort);
    }

    /// @dev More asset than short, beyond the tolerance of the position.
    uint256 internal constant GAP = 0.02e18;

    function _unbalanced() internal {
        Book memory b = _book();
        b.asset += GAP;
        vault.setBook(b);
        deal(address(asset), address(vault), b.asset);
        vault.judge();
    }
}
