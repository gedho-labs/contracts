// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoMarket} from "../../src/interfaces/IGedhoMarket.sol";
import {IGedhoMarkets} from "../../src/interfaces/IGedhoMarkets.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {GedhoMarkets} from "../../src/market/GedhoMarkets.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {MarketSetup} from "./MarketSetup.sol";

contract ListedVault {
    IGedhoMarket public market;
    address public codec;
    address public queue;
    address public series;
    address public oracle;

    constructor(IGedhoMarket market_, address codec_, address[3] memory others) {
        market = market_;
        codec = codec_;
        (queue, series, oracle) = (others[0], others[1], others[2]);
    }
}

contract ListedZap {
    address public sharePool;
    address public vault;

    constructor(address pool, address vault_) {
        sharePool = pool;
        vault = vault_;
    }
}

contract GedhoMarketsTest is MarketSetup {
    GedhoMarkets internal list;
    GedhoMarket internal market;
    ListedVault internal vault;
    address internal codec = makeAddr("gedho.codec");
    address internal sharePool = makeAddr("gedho.sharePool");
    address internal queue = makeAddr("gedho.queue");
    address internal series = makeAddr("gedho.series");
    address internal oracle = makeAddr("gedho.oracle");

    function setUp() public {
        vm.warp(1_796_000_400);
        _deployControl();
        usdg = _newUsdg();
        _prepareTerms(usdg, 1600e8);
        market = _newMarket();
        vault = _listed(market);
        list = new GedhoMarkets(control);
    }

    function test_adminAddsAndReadersFindTheSetAndSharePool() public {
        uint256 id = _add(address(vault));
        assertEq(id, 1);
        assertEq(list.count(), 1);
        assertEq(list.activeCount(), 1);
        assertEq(list.activeAt(0), 1);
        assertEq(list.idOf("ETH"), 1);
        assertEq(list.idOfVault(address(vault)), 1);
        assertEq(list.labelOf(1), "ETH");
        (IGedhoMarkets.Set memory set, bool closed) = list.get(1);
        assertEq(set.vault, address(vault));
        assertFalse(closed);
        assertEq(list.sharePool(1), sharePool);
    }

    function test_secondActiveMarketWithTheSameLabelReverts() public {
        _add(address(vault));
        ListedVault other = _listed(market);
        IGedhoMarkets.Set memory set = _set(address(other));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IGedhoMarkets.LabelTaken.selector, "ETH"));
        list.add(set);
    }

    function test_closedMarketFreesTheLabelAndStaysOnTheList() public {
        _add(address(vault));
        vm.prank(admin);
        list.close(1);
        assertEq(list.activeCount(), 0);
        assertEq(list.idOf("ETH"), 0);
        (, bool closed) = list.get(1);
        assertTrue(closed);
        assertEq(list.idOfVault(address(vault)), 1);

        GedhoMarket nextMarket = new GedhoMarket(market.terms(), address(usdg));
        ListedVault nextVault = _listed(nextMarket);
        uint256 id = _add(address(nextVault));
        assertEq(id, 2);
        assertEq(list.idOf("ETH"), 2);
        assertEq(list.activeCount(), 1);
        assertEq(list.activeAt(0), 2);
    }

    function test_onlyAdminAddsOrCloses() public {
        IGedhoMarkets.Set memory set = _set(address(vault));
        vm.expectRevert(IGedhoMarkets.NotAdmin.selector);
        list.add(set);
        _add(address(vault));
        vm.expectRevert(IGedhoMarkets.NotAdmin.selector);
        list.close(1);
    }

    function test_sameVaultCannotBeListedTwice() public {
        _add(address(vault));
        IGedhoMarkets.Set memory set = _set(address(vault));
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IGedhoMarkets.AlreadyListed.selector, address(vault))
        );
        list.add(set);
    }

    function test_vaultOfAnotherMarketIsRejected() public {
        ListedVault other = _listed(new GedhoMarket(market.terms(), address(usdg)));
        IGedhoMarkets.Set memory set = _set(address(vault));
        set.vault = address(other);
        vm.prank(admin);
        vm.expectRevert(IGedhoMarkets.BadSet.selector);
        list.add(set);
    }

    function test_missingAddressIsRejected() public {
        IGedhoMarkets.Set memory set = _set(address(vault));
        set.zap = address(0);
        vm.prank(admin);
        vm.expectRevert(IGedhoMarkets.BadSet.selector);
        list.add(set);
    }

    function test_zapOfAnotherVaultIsRejected() public {
        IGedhoMarkets.Set memory set = _set(address(vault));
        set.zap = address(new ListedZap(sharePool, makeAddr("gedho.otherVault")));
        vm.prank(admin);
        vm.expectRevert(IGedhoMarkets.BadSet.selector);
        list.add(set);
    }

    /// @dev The queue, the series and the oracle of a set must be those of its vault.
    function test_contractsOfAnotherVaultAreRejected() public {
        for (uint256 i; i < 3; ++i) {
            IGedhoMarkets.Set memory set = _set(address(vault));
            address wrong = makeAddr("gedho.otherContract");
            if (i == 0) set.queue = wrong;
            else if (i == 1) set.series = wrong;
            else set.oracle = wrong;
            vm.prank(admin);
            vm.expectRevert(IGedhoMarkets.BadSet.selector);
            list.add(set);
        }
    }

    function _listed(IGedhoMarket market_) private returns (ListedVault) {
        return new ListedVault(market_, codec, [queue, series, oracle]);
    }

    function _add(address vault_) private returns (uint256) {
        IGedhoMarkets.Set memory set = _set(vault_);
        vm.prank(admin);
        return list.add(set);
    }

    function _set(address vault_) private returns (IGedhoMarkets.Set memory set) {
        set.market = address(ListedVault(vault_).market());
        set.vault = vault_;
        set.queue = queue;
        set.series = series;
        set.oracle = oracle;
        set.codec = ListedVault(vault_).codec();
        set.zap = address(new ListedZap(sharePool, vault_));
    }

    function _newUsdg() private returns (MockToken) {
        return new MockToken("USDG", 6);
    }
}
