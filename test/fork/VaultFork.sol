// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ControlSetup} from "../control/ControlSetup.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {ExtensionHarness} from "../vault/ExtensionHarness.sol";
import {IVaultHarness, VaultHarness} from "../vault/VaultHarness.sol";
import {StandInSeries} from "../vault/VaultSettlement.t.sol";
import {WindDownHarness} from "../vault/WindDownHarness.sol";

/// @notice The vault and its harness for the ETH market, with the live Lighter, USDG, Chainlink and
/// Uniswap of Robinhood Chain.
abstract contract VaultFork is ControlSetup {
    IZkLighter internal constant LIGHTER = IZkLighter(RobinhoodChain.ZK_LIGHTER);
    IERC20 internal constant USDG = IERC20(RobinhoodChain.USDG);

    GedhoMarket internal market;
    StandInSeries internal series;
    IVaultHarness internal vault;

    function _deployVault() internal {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        _deployControl();
        VaultAddresses memory a;
        market = new GedhoMarket(MarketFile.read("markets/ETH.json"), address(USDG));
        a.market = market;
        a.control = control;
        a.queue = makeAddr("gedho.queue");
        series = new StandInSeries();
        a.series = address(series);
        a.oracle = makeAddr("gedho.oracle");
        a.lighter = RobinhoodChain.ZK_LIGHTER;
        a.swapRouter = RobinhoodChain.UNISWAP_V3_SWAP_ROUTER;
        a.poolFactory = RobinhoodChain.UNISWAP_V3_FACTORY;
        a.positionManager = RobinhoodChain.UNISWAP_V3_POSITION_MANAGER;
        address codec = address(new MockCodec(market, RobinhoodChain.ZK_LIGHTER));
        address proxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        address extension = address(new ExtensionHarness(a, proxy));
        address windDown = address(new WindDownHarness(a, proxy));
        address implementation = address(new VaultHarness(a, extension, windDown));
        bytes memory data = abi.encodeCall(IVaultMain.initialize, (codec));
        vault = IVaultHarness(address(new ERC1967Proxy(implementation, data)));
    }
}
