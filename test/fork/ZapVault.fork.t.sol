// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {IGedhoZap} from "../../src/interfaces/IGedhoZap.sol";
import {GedhoZap} from "../../src/zap/GedhoZap.sol";
import {TeamPosition} from "./TeamPosition.sol";
import {VaultFork} from "./VaultFork.sol";
import {StandInPacks, StandInZapQueue} from "./ZapStandIns.sol";

/// @notice Trades in the FV pool leave the vault as it is: its books, the number of shares, the
/// funding index and the price of a share.
contract ZapVaultForkTest is VaultFork {
    GedhoZap internal zap;
    address internal alice = makeAddr("gedho.alice");

    function setUp() public {
        _deployVault();
        uint256 seed = market.terms().seedDeposit;
        vm.prank(address(LIGHTER));
        USDG.transfer(admin, seed);
        vm.startPrank(admin);
        USDG.approve(address(vault), seed);
        vault.seed();
        vm.stopPrank();

        IERC20 fv = IERC20(address(vault));
        zap = new GedhoZap(
            market,
            IGedhoVault(address(vault)),
            IGedhoQueue(address(new StandInZapQueue(fv, USDG))),
            IGedhoSeries(address(new StandInPacks(fv))),
            RobinhoodChain.UNISWAP_V3_SWAP_ROUTER,
            RobinhoodChain.UNISWAP_V3_FACTORY
        );
        zap.createSharePool();
        // The seed shares are the only FV there is; ten of them go to the pool with ten USDG.
        vm.prank(P.DEAD);
        fv.transfer(address(this), 10e18);
        vm.prank(address(LIGHTER));
        USDG.transfer(address(this), 10e6);
        fv.approve(address(TeamPosition.POSITIONS), 10e18);
        USDG.approve(address(TeamPosition.POSITIONS), 10e6);
        TeamPosition.add(address(fv), address(USDG), P.SHARE_POOL_FEE, 0.95e6, 1.05e6, 10e18, 10e6);
    }

    function test_poolTradesLeaveTheVault() public {
        bytes memory book = abi.encode(vault.book());
        uint256 supply = vault.totalSupply();
        int256 index = vault.fundingIndex();
        uint256 price = vault.sharePrice();
        int256 nav = vault.nav();

        vm.prank(address(LIGHTER));
        USDG.transfer(alice, 2e6);
        vm.startPrank(alice);
        USDG.approve(address(zap), 2e6);
        (uint256 shares,) = zap.buyShares(2e6, 1.05e6, 0, block.timestamp, _noPermit());
        IERC20(address(vault)).approve(address(zap), shares);
        (uint256 usdgBack,) = zap.sellShares(shares, 0.95e6, 0, block.timestamp, _noPermit());
        vm.stopPrank();

        assertGt(shares, 0);
        assertGt(usdgBack, 0);
        assertEq(abi.encode(vault.book()), book, "book");
        assertEq(vault.totalSupply(), supply, "N");
        assertEq(vault.fundingIndex(), index, "index");
        assertEq(vault.sharePrice(), price, "price of a share");
        assertEq(vault.nav(), nav, "NAV");
    }

    function _noPermit() private pure returns (IGedhoZap.Permit memory p) {}
}
