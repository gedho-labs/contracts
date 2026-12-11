// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {Book} from "../../src/types/GedhoTypes.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {ReferenceBook} from "../reference/ReferenceBook.sol";
import {IVaultHarness} from "../vault/VaultHarness.sol";

/// @notice Random life of a vault: prices, funding, trades with their costs, and money on its way.
contract VaultHandler is CommonBase, StdCheats, StdUtils {
    IVaultHarness internal immutable VAULT;
    MockLighter internal immutable LIGHTER;
    MockOracle internal immutable FEED;
    MockToken internal immutable USDG;
    MockToken internal immutable ASSET;
    uint48 internal immutable ACCOUNT;
    uint256 internal immutable SCALE;
    uint256 internal immutable LOT;
    uint16 internal immutable MARKET;

    uint32 public price;
    uint256 public commands;
    /// @dev Lowest index so far. A series that opened there has the largest claim.
    int256 public lowestIndex;
    mapping(bytes32 action => uint256) public done;

    constructor(
        IVaultHarness vault,
        MockLighter lighter,
        MockOracle feed,
        MockToken usdg,
        MockToken asset,
        uint32 startPrice
    ) {
        (VAULT, LIGHTER, FEED, USDG, ASSET) = (vault, lighter, feed, usdg, asset);
        ACCOUNT = vault.lighterAccount();
        SCALE = vault.market().valueScale();
        LOT = vault.market().shortLot();
        MARKET = vault.market().terms().lighterMarket;
        price = startPrice;
        usdg.approve(address(lighter), type(uint256).max);
    }

    modifier counted(bytes32 action) {
        ++done[action];
        _;
        int256 index = VAULT.fundingIndex();
        if (index < lowestIndex) lowestIndex = index;
    }

    // ---------------------------------------------------------------- market

    function movePrice(uint32 to) external counted("price") {
        price = uint32(bound(to, 120_000, 210_000));
        FEED.push(int256(uint256(price)) * 1e6);
        LIGHTER.setPrice(MARKET, price);
    }

    function breakChainlink(bool broken) external counted("chainlink") {
        FEED.setBroken(broken);
    }

    /// @dev Up to 2 USD for one unit in either direction.
    function fund(int256 perUnit) external counted("funding") {
        vm.warp((vm.getBlockTimestamp() / 1 hours + 1) * 1 hours);
        LIGHTER.settleFunding(MARKET, bound(perUnit, -2e8, 2e8));
        uint256 hour = vm.getBlockTimestamp();
        VAULT.applyFunding(uint64(hour), LIGHTER.fundingAt(ACCOUNT, hour));
    }

    /// @dev Closes short and sells as much of the asset, or the other way around, 1% around Chainlink.
    function trade(uint256 lots, bool opens, uint256 shortBps, uint256 assetBps)
        external
        counted("trade")
    {
        Book memory b = VAULT.book();
        lots = bound(lots, 1, 2000);
        uint256 amount = lots * LOT;
        if (!opens && amount >= b.shortSize) return;
        if (opens && b.shortSize + amount > 80_000 * LOT) return;
        uint256 usdg = lots * _near(assetBps);
        if (opens && b.capitalCash < usdg) return;

        uint256 notional = _tradeShort(lots, opens, _near(shortBps));
        if (notional == 0) return;
        _tradeAsset(amount, usdg, opens);
        VAULT.chargeCost(++commands, _cost(amount, notional, usdg, opens));
        ++done["filled trade"];
    }

    /// @dev Cents, 1% around Chainlink.
    function _near(uint256 bps) private view returns (uint256) {
        return uint256(price) * bound(bps, 9900, 10_100) / 10_000;
    }

    function _tradeShort(uint256 lots, bool opens, uint256 at) private returns (uint256 notional) {
        LIGHTER.setBookPrice(MARKET, uint32(at));
        (, notional) = LIGHTER.trade(ACCOUNT, opens, lots, opens ? 1 : type(uint32).max);
        LIGHTER.setPrice(MARKET, price);
        if (notional == 0) return 0;
        if (opens) VAULT.openShort(lots * LOT, notional);
        else VAULT.closeShort(lots * LOT, notional);
    }

    /// @dev What both trades lost against Chainlink.
    function _cost(uint256 amount, uint256 notional, uint256 usdg, bool opens)
        private
        view
        returns (int256 cost)
    {
        uint256 p = uint256(price) * 1e6;
        int256 down = ReferenceBook.valueDown(amount, p, SCALE);
        int256 up = ReferenceBook.valueUp(amount, p, SCALE);
        if (opens) return up - int256(notional) + int256(usdg) - down;
        return int256(notional) - down + up - int256(usdg);
    }

    function _tradeAsset(uint256 amount, uint256 usdg, bool buys) private {
        Book memory b = VAULT.book();
        if (buys) {
            ASSET.mint(address(VAULT), amount);
            vm.prank(address(VAULT));
            USDG.transfer(address(this), usdg);
            (b.asset, b.capitalCash) = (b.asset + amount, b.capitalCash - usdg);
        } else {
            vm.prank(address(VAULT));
            ASSET.transfer(address(this), amount);
            USDG.mint(address(VAULT), usdg);
            (b.asset, b.capitalCash) = (b.asset - amount, b.capitalCash + usdg);
        }
        VAULT.setBook(b);
    }

    // ---------------------------------------------------------------- money

    function sweep() external counted("sweep") {
        try VAULT.sweepFunding() {
            ++done["opened sweep"];
        } catch (bytes memory reason) {
            _allow(reason);
        }
    }

    function deposit(uint256 reserved) external counted("deposit") {
        VAULT.setReservedCapital(bound(reserved, 0, 5000e6));
        try VAULT.depositCollateral() {
            ++done["sent deposit"];
        } catch (bytes memory reason) {
            _allow(reason);
        }
    }

    function collect() external counted("collect") {
        if (VAULT.collect() != 0) ++done["collected"];
    }

    function processLighter(uint64 n) external counted("process") {
        LIGHTER.process(uint64(bound(n, 0, LIGHTER.openPriorityRequestCount())));
    }

    function finishWithdrawals() external counted("finish") {
        LIGHTER.finishWithdrawals(address(VAULT));
    }

    function report() external counted("report") {
        VAULT.setWithdrawalsExecuted(LIGHTER.withdrawalsExecuted(address(VAULT)));
    }

    /// @dev The operator takes money out of Lighter with the API key.
    function withdrawWithKey(uint256 amount) external counted("key") {
        LIGHTER.withdrawWithKey(ACCOUNT, bound(amount, 1e6, 50e6));
    }

    // ---------------------------------------------------------------- strangers

    function payVault(uint256 amount) external counted("pay") {
        uint256 pending = LIGHTER.getPendingBalance(address(VAULT), P.LIGHTER_ASSET_USDG);
        if (pending == 0) return;
        LIGHTER.withdrawPendingBalance(
            address(VAULT), P.LIGHTER_ASSET_USDG, uint128(bound(amount, 1, pending))
        );
    }

    function giveToVault(uint256 usdg, uint256 amount) external counted("gift") {
        USDG.mint(address(VAULT), bound(usdg, 0, 10e6));
        ASSET.mint(address(VAULT), bound(amount, 0, 100 * LOT));
    }

    function giveToLighter(uint256 amount) external counted("gift at Lighter") {
        amount = bound(amount, 1, 10e6);
        USDG.mint(address(this), amount);
        LIGHTER.gift(ACCOUNT, amount);
    }

    /// @dev Only a call that has nothing to do may fail.
    function _allow(bytes memory reason) private pure {
        require(bytes4(reason) == IVaultErrors.NothingToDo.selector, "unexpected failure");
    }
}
