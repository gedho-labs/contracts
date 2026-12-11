// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Test} from "forge-std/Test.sol";

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IUniswapV3Periphery} from "../../src/interfaces/IUniswapV3.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";

/// @notice Checks every address of RobinhoodChain.sol against the live chain.
contract RobinhoodChainForkTest is Test {
    function setUp() public view {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
    }

    function test_usdgDecimals() public view {
        assertEq(
            IERC20Metadata(RobinhoodChain.USDG).decimals(), RobinhoodChain.USDG_DECIMALS, "decimals"
        );
        assertEq(IERC20Metadata(RobinhoodChain.USDG).symbol(), "USDG", "symbol");
    }

    function test_uniswapAddressesBelongTogether() public view {
        _assertPeriphery(RobinhoodChain.UNISWAP_V3_SWAP_ROUTER);
        _assertPeriphery(RobinhoodChain.UNISWAP_V3_POSITION_MANAGER);
    }

    function test_zkLighterAnswers() public {
        // An address without a Lighter account has index 0.
        address nobody = makeAddr("gedho.nobody");
        assertEq(IZkLighter(RobinhoodChain.ZK_LIGHTER).addressToAccountIndex(nobody), 0);
    }

    function _assertPeriphery(address periphery) private view {
        assertEq(
            IUniswapV3Periphery(periphery).factory(), RobinhoodChain.UNISWAP_V3_FACTORY, "factory"
        );
    }
}
