// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {ISwapRouter02, IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {Book, Command, CommandKind} from "../../src/types/GedhoTypes.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {VaultFork} from "./VaultFork.sol";

interface IWETH9 {
    function deposit() external payable;
}

/// @notice assetPrice() and swapForCommand with the live WETH/USDG pool and Chainlink.
contract VaultSwapForkTest is VaultFork {
    address internal operator = makeAddr("gedho.operator");
    MarketTerms internal terms;
    IERC20 internal weth;

    function setUp() public {
        _deployVault();
        vault.useRealPrice();
        vault.forceOperator(operator, true);
        terms = market.terms();
        weth = IERC20(terms.asset);
    }

    function _chainlink() internal view returns (uint256) {
        (, int256 answer,,,) = IAggregatorV3(terms.priceFeed).latestRoundData();
        return uint256(answer);
    }

    /// @dev Wrapped ETH, as anyone gets it.
    function _wrap(address to, uint256 amount) internal {
        vm.deal(to, amount);
        vm.prank(to);
        IWETH9(address(weth)).deposit{value: amount}();
    }

    function _usdg(address to, uint256 amount) internal {
        vm.prank(address(LIGHTER));
        USDG.transfer(to, amount);
    }

    function _issue(CommandKind kind, bool sells, uint256 limit) internal returns (uint256) {
        Command memory c;
        c.kind = kind;
        c.sellsAsset = sells;
        c.assetLimit = limit;
        c.issuedAt = uint64(vm.getBlockTimestamp());
        return vault.issueCommand(c);
    }

    /// @dev Chainlink agrees with the average of the live pool.
    function test_livePrice() public view {
        assertEq(vault.assetPrice(), _chainlink());
    }

    function test_sellInTheLivePool() public {
        uint256 amount = 0.01e18;
        Book memory b;
        b.asset = amount;
        vault.setBook(b);
        _wrap(address(vault), amount);
        uint256 id = _issue(CommandKind.Adjust, true, amount);
        uint256 price = vault.assetPrice();

        vm.prank(operator);
        uint256 out = vault.swapForCommand(id, amount, 0);

        uint256 least = (amount * price * (10_000 - terms.swapToleranceBps) + 1e24 - 1) / 1e24;
        assertGe(out, least, "within 1.5% of Chainlink");
        assertEq(weth.balanceOf(address(vault)), 0, "sold");
        assertEq(USDG.balanceOf(address(vault)), out, "paid");
        assertEq(weth.allowance(address(vault), RobinhoodChain.UNISWAP_V3_SWAP_ROUTER), 0);
        b = vault.book();
        assertEq(b.asset, 0);
        assertEq(b.capitalCash, out);
        assertEq(vault.command(id).cost, int256((amount * price + 1e20 - 1) / 1e20) - int256(out));
    }

    function test_buyInTheLivePool() public {
        uint256 usdg = 20e6;
        Book memory e;
        e.capitalCash = usdg;
        Book memory leaving;
        vault.setRoundBooks(e, leaving, 0);
        _usdg(address(vault), usdg);
        uint256 id = _issue(CommandKind.Entry, false, 1e18);
        uint256 price = vault.assetPrice();

        vm.prank(operator);
        uint256 out = vault.swapForCommand(id, usdg, 0);

        uint256 worst = price * (10_000 + terms.swapToleranceBps);
        uint256 least = (usdg * 1e20 * 10_000 + worst - 1) / worst;
        assertGe(out, least, "within 1.5% of Chainlink");
        assertEq(weth.balanceOf(address(vault)), out, "bought");
        assertEq(USDG.balanceOf(address(vault)), 0, "paid");
        (Book memory entry,) = vault.roundBooks();
        assertEq(entry.asset, out);
        assertEq(entry.capitalCash, 0);
    }

    function test_moreThanTheCommandFails() public {
        Book memory b;
        b.asset = 0.02e18;
        vault.setBook(b);
        _wrap(address(vault), 0.02e18);
        uint256 id = _issue(CommandKind.Adjust, true, 0.01e18);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.AboveLimit.selector, 0.01e18));
        vault.swapForCommand(id, 0.01e18 + 1, 0);
    }

    /// @dev Someone sells into the pool in the same block: the average of ten minutes and Chainlink still
    /// agree, but the vault would sell far below Chainlink, so its sale fails.
    function test_manipulatedLivePoolFails() public {
        uint256 amount = 0.01e18;
        Book memory b;
        b.asset = amount;
        vault.setBook(b);
        _wrap(address(vault), amount);
        uint256 id = _issue(CommandKind.Adjust, true, amount);

        address whale = makeAddr("whale");
        uint256 dump = _wethToMovePoolDown(300);
        _wrap(whale, dump);
        vm.startPrank(whale);
        weth.approve(RobinhoodChain.UNISWAP_V3_SWAP_ROUTER, dump);
        ISwapRouter02(RobinhoodChain.UNISWAP_V3_SWAP_ROUTER)
            .exactInputSingle(
                ISwapRouter02.ExactInputSingleParams(
                    address(weth),
                    address(USDG),
                    IUniswapV3Pool(terms.pool).fee(),
                    whale,
                    dump,
                    0,
                    0
                )
            );
        vm.stopPrank();

        assertEq(vault.assetPrice(), _chainlink(), "the average did not move");
        vm.prank(operator);
        vm.expectRevert("Too little received");
        vault.swapForCommand(id, amount, 0);
    }

    /// @dev WETH that lowers the USD price of WETH in the pool by about `bps`, from its liquidity at the
    /// current price. WETH as token0: Δ(1/√P) = Δx / L. WETH as token1: Δ√P = Δy / L.
    function _wethToMovePoolDown(uint256 bps) internal view returns (uint256) {
        IUniswapV3Pool pool = IUniswapV3Pool(terms.pool);
        (uint160 sqrtPrice,,,,,,) = pool.slot0();
        uint256 liquidity = ILiquidity(address(pool)).liquidity();
        // The price falls by twice the change of √P.
        if (pool.token0() == address(weth)) {
            return liquidity * (1 << 96) / sqrtPrice * bps / 20_000;
        }
        return liquidity * sqrtPrice / (1 << 96) * bps / 20_000;
    }
}

interface ILiquidity {
    function liquidity() external view returns (uint128);
}
