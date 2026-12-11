// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {MarketFile} from "../../script/MarketFile.sol";
import {LighterCodec} from "../../src/codec/LighterCodec.sol";
import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IVaultEvents, IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {LighterCommands} from "../../src/libraries/LighterCommands.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {ControlSetup} from "../control/ControlSetup.sol";
import {ExtensionHarness} from "../vault/ExtensionHarness.sol";
import {IVaultHarness, VaultHarness} from "../vault/VaultHarness.sol";
import {WindDownHarness} from "../vault/WindDownHarness.sol";

/// @notice deposit, changePubKey, createOrder and withdraw on the live Lighter contract. The engine does
/// not run in a fork, so only the contract side is checked: the calls succeed and emit.
contract LighterCodecForkTest is ControlSetup {
    IZkLighter internal constant LIGHTER = IZkLighter(RobinhoodChain.ZK_LIGHTER);
    IERC20 internal constant USDG = IERC20(RobinhoodChain.USDG);
    bytes32 internal constant REQUEST =
        keccak256("NewPriorityRequest(address,uint64,uint8,bytes,uint64)");

    ILighterCodec internal codec;
    IVaultHarness internal vault;

    function setUp() public {
        assertEq(block.chainid, RobinhoodChain.CHAIN_ID, "not a Robinhood Chain fork");
        _deployControl();
        GedhoMarket market = new GedhoMarket(MarketFile.read(_file()), address(USDG));
        codec = ILighterCodec(_codec(market));

        VaultAddresses memory a;
        a.market = market;
        a.control = control;
        a.queue = makeAddr("gedho.queue");
        a.series = makeAddr("gedho.series");
        a.oracle = makeAddr("gedho.oracle");
        a.lighter = RobinhoodChain.ZK_LIGHTER;
        a.swapRouter = RobinhoodChain.UNISWAP_V3_SWAP_ROUTER;
        a.poolFactory = RobinhoodChain.UNISWAP_V3_FACTORY;
        a.positionManager = RobinhoodChain.UNISWAP_V3_POSITION_MANAGER;
        address proxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        address extension = address(new ExtensionHarness(a, proxy));
        address windDown = address(new WindDownHarness(a, proxy));
        address implementation = address(new VaultHarness(a, extension, windDown));
        vault = IVaultHarness(
            address(
                new ERC1967Proxy(
                    implementation, abi.encodeCall(IVaultMain.initialize, (address(codec)))
                )
            )
        );

        uint256 seed = market.terms().seedDeposit;
        vm.prank(address(LIGHTER));
        USDG.transfer(admin, seed);
        vm.startPrank(admin);
        USDG.approve(address(vault), seed);
        vault.seed();
        vm.stopPrank();
    }

    function _file() internal view virtual returns (string memory) {
        return "markets/ETH.json";
    }

    function _worstPrice() internal view virtual returns (uint256) {
        return 4000e8;
    }

    function test_depositEmitsDeposit() public {
        uint48 account = vault.lighterAccount();
        uint256 amount = 14e6;
        vm.expectEmit(address(LIGHTER));
        emit IZkLighter.Deposit(account, address(vault), 3, 0, uint128(amount));
        vm.expectEmit(address(vault));
        emit IVaultEvents.CollateralDeposited(amount, 20e6);
        assertEq(vault.depositCollateral(), amount);
        assertEq(USDG.balanceOf(address(vault)), 0);
    }

    function test_changePubKeyCreateOrderAndWithdrawEmitRequests() public {
        uint48 account = vault.lighterAccount();
        bytes memory key = new bytes(40);
        key[0] = 0x01;
        _command(codec.setApiKey(account, 4, key));
        _command(codec.closeShort(account, 0, _worstPrice()));
        _command(codec.withdraw(account, 1e6));
        _command(codec.removeApiKey(account, 4));
        assertEq(codec.removeApiKey(account, 4), _encodedOwnerless(account));
    }

    function _command(bytes memory data) internal {
        vm.recordLogs();
        vault.sendCommand(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(LIGHTER) && logs[i].topics[0] == REQUEST) ++count;
        }
        assertEq(count, 1);
    }

    function _encodedOwnerless(uint48 account) private pure returns (bytes memory) {
        return abi.encodeCall(IZkLighter.changePubKey, (account, 4, LighterCommands.ownerlessKey()));
    }

    function _codec(GedhoMarket market) private returns (address) {
        address implementation =
            address(new LighterCodec(market, RobinhoodChain.ZK_LIGHTER, control));
        return
            address(new ERC1967Proxy(implementation, abi.encodeCall(ILighterCodec.initialize, ())));
    }
}
