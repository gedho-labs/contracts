// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IUniswapV3Factory, IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";
import {EntryChoice, EntryPayout, Series} from "../../src/types/GedhoTypes.sol";
import {QueueSetup} from "../queue/QueueSetup.sol";
import {TeamPosition} from "./TeamPosition.sol";

/// @notice A queued entry with the choice Fix + USDG ends with Fix and USDG for its owner, who signed
/// only the deposit. The Yield sells in a pool of the live Uniswap v3.
contract QueueChoiceForkTest is QueueSetup {
    function _queueUniswap() internal pure override returns (address, address) {
        return (RobinhoodChain.UNISWAP_V3_SWAP_ROUTER, RobinhoodChain.UNISWAP_V3_FACTORY);
    }

    function test_fixAndUsdgWithOneSignature() public {
        seriesInfo.openPacks(
            address(vault), uint64(block.timestamp + 30 days), 1e36 / vault.sharePrice()
        );
        Series memory s = seriesInfo.seriesInfo(1);
        _yieldPool(s.yield, 200e6);

        // The only transaction of the owner.
        _request(alice, 1000e6, 0, EntryChoice(EntryPayout.FixAndUsdg, 1, 0.003e6));

        _finalRound();
        vm.prank(makeAddr("gedho.bot"));
        (EntryPayout payout,, uint256 packs, uint256 usdgOut) = q.fulfillEntry(1);

        assertEq(uint8(payout), uint8(EntryPayout.FixAndUsdg));
        assertGt(packs, 0);
        assertEq(IERC20(s.fix).balanceOf(alice), packs);
        assertEq(IERC20(s.yield).balanceOf(alice), 0);
        assertGe(usdgOut, packs * 0.003e6 / 1e18);
        assertEq(usdg.balanceOf(alice), usdgOut);
        assertEq(IERC20(s.yield).balanceOf(address(q)), 0);
    }

    /// @dev The Yield pool at $0.0040 with USDG of the team from $0.0030 to $0.0040.
    function _yieldPool(address yield, uint256 amount) private {
        IUniswapV3Pool pool = IUniswapV3Pool(
            IUniswapV3Factory(RobinhoodChain.UNISWAP_V3_FACTORY)
                .createPool(yield, address(usdg), P.YIELD_POOL_FEE)
        );
        pool.initialize(SqrtPrice.at(yield, address(usdg), 0.004e6, 1e18));
        usdg.mint(address(this), amount);
        usdg.approve(address(TeamPosition.POSITIONS), amount);
        TeamPosition.add(yield, address(usdg), P.YIELD_POOL_FEE, 0.003e6, 0.004e6, 0, amount);
    }
}
