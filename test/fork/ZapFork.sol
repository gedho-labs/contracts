// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test} from "forge-std/Test.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {IGedhoZap} from "../../src/interfaces/IGedhoZap.sol";
import {IUniswapV3Factory, IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {GedhoZap} from "../../src/zap/GedhoZap.sol";
import {TeamPosition} from "./TeamPosition.sol";
import {StandInPacks, StandInShares, StandInZapQueue} from "./ZapStandIns.sol";

/// @notice The zap, the live USDG and the live Uniswap v3 of Robinhood Chain. FV, the series and the
/// queue stand in for the Gedho contracts.
abstract contract ZapFork is Test {
    IERC20 internal constant USDG = IERC20(RobinhoodChain.USDG);
    IUniswapV3Factory internal constant FACTORY =
        IUniswapV3Factory(RobinhoodChain.UNISWAP_V3_FACTORY);

    GedhoMarket internal market;
    StandInShares internal fv;
    StandInPacks internal packs;
    StandInZapQueue internal queue;
    GedhoZap internal zap;
    address internal team = makeAddr("gedho.team");
    address internal alice = makeAddr("gedho.alice");

    function setUp() public virtual {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        market = new GedhoMarket(MarketFile.read("markets/ETH.json"), address(USDG));
        fv = new StandInShares();
        packs = new StandInPacks(IERC20(address(fv)));
        queue = new StandInZapQueue(IERC20(address(fv)), USDG);
        zap = new GedhoZap(
            market,
            IGedhoVault(address(fv)),
            IGedhoQueue(address(queue)),
            IGedhoSeries(address(packs)),
            RobinhoodChain.UNISWAP_V3_SWAP_ROUTER,
            RobinhoodChain.UNISWAP_V3_FACTORY
        );
    }

    // ---------------------------------------------------------------- money

    /// @dev Lighter holds USDG of many accounts.
    function _usdg(address to, uint256 amount) internal {
        vm.prank(RobinhoodChain.ZK_LIGHTER);
        USDG.transfer(to, amount);
    }

    function _approveZap(address owner, IERC20 token, uint256 amount) internal {
        vm.prank(owner);
        token.approve(address(zap), amount);
    }

    function _noPermit() internal pure returns (IGedhoZap.Permit memory p) {}

    /// @dev T5: nothing of any token stays with the zap.
    function _zapIsEmpty() internal view {
        assertEq(USDG.balanceOf(address(zap)), 0, "USDG in the zap");
        assertEq(fv.balanceOf(address(zap)), 0, "FV in the zap");
        uint256 id = packs.currentSeries();
        if (id != 0) {
            Series memory s = packs.seriesInfo(id);
            assertEq(IERC20(s.fix).balanceOf(address(zap)), 0, "Fix in the zap");
            assertEq(IERC20(s.yield).balanceOf(address(zap)), 0, "Yield in the zap");
        }
    }

    // ---------------------------------------------------------------- pools

    /// @dev The FV pool at $1 with `usdg` and as much FV, from 2% below to 2% above.
    function _sharePoolWith(uint256 usdg) internal returns (IUniswapV3Pool pool) {
        pool = IUniswapV3Pool(zap.createSharePool());
        _addLiquidity(address(fv), P.SHARE_POOL_FEE, 0.98e6, 1.02e6, usdg * 1e12, usdg);
    }

    /// @dev A series of one dollar a pack and its Yield pool with the USDG of the team on one side, from
    /// $0.0030 to $0.0040 a Yield.
    function _seriesWithPool(uint256 usdg) internal returns (Series memory s) {
        packs.open(1e18 * 1e18 / fv.sharePrice(), uint64(block.timestamp + 30 days));
        s = packs.seriesInfo(packs.currentSeries());
        zap.createPool(packs.currentSeries());
        _addLiquidity(s.yield, P.YIELD_POOL_FEE, 0.003e6, 0.004e6, 0, usdg);
    }

    /// @dev Liquidity of the team between two prices in USDG for 1e18 of `token`.
    function _addLiquidity(
        address token,
        uint24 fee,
        uint256 low,
        uint256 high,
        uint256 tokenAmount,
        uint256 usdgAmount
    ) internal {
        _usdg(team, usdgAmount);
        if (token == address(fv)) fv.mint(team, tokenAmount);
        vm.startPrank(team);
        USDG.approve(address(TeamPosition.POSITIONS), usdgAmount);
        IERC20(token).approve(address(TeamPosition.POSITIONS), tokenAmount);
        TeamPosition.add(token, address(USDG), fee, low, high, tokenAmount, usdgAmount);
        vm.stopPrank();
    }

    /// @dev USDG for 1e18 of `token` in `pool` now, as the test reads it.
    function _priceIn(IUniswapV3Pool pool, address token) internal view returns (uint256) {
        (uint160 root,,,,,,) = pool.slot0();
        if (token < address(USDG)) {
            return Math.mulDiv(Math.mulDiv(root, root, 1 << 96), 1e18, 1 << 96);
        }
        return Math.mulDiv(Math.mulDiv(1e18, 1 << 96, root), 1 << 96, root);
    }
}
