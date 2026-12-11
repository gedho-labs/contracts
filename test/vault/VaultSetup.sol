// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {MockFactory} from "../mocks/MockFactory.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {ExtensionHarness} from "./ExtensionHarness.sol";
import {IVaultHarness, VaultHarness} from "./VaultHarness.sol";
import {WindDownHarness} from "./WindDownHarness.sol";

/// @notice The vault behind its proxy, with a mock Lighter and Chainlink. The asset is at 1,600 USD.
abstract contract VaultSetup is MarketSetup {
    uint32 internal constant START_PRICE = 160_000;

    address internal stranger = makeAddr("gedho.stranger");
    MockLighter internal lighter;
    GedhoMarket internal market;
    MockCodec internal codec;
    MockSwapRouter internal router;
    IVaultHarness internal vault;
    /// @dev Second and third contract of the code of the vault.
    address internal vaultExtension;
    address internal vaultWindDown;

    function setUp() public virtual {
        vm.warp(1_796_000_400); // on the hour
        _deployControl();
        usdg = _newUsdg();
        lighter = new MockLighter(usdg);
        usdg.mint(address(lighter), 1e15);
        // The oracle that most suites give the vault is only an address, without a second reporter.
        vm.mockCall(
            makeAddr("gedho.oracle"),
            abi.encodeWithSelector(IReportOracle.secondReporter.selector),
            abi.encode(address(0))
        );
        _deploy();
    }

    /// @dev The contracts of one market.
    function _deploy() internal virtual {
        _prepareTerms(usdg, uint256(START_PRICE) * 1e6);
        _deployTerms();
    }

    function _deployTerms() internal {
        market = _newMarket();
        lighter.addMarket(terms.lighterMarket, terms.maintenanceMarginBps);
        _setPrice(START_PRICE);
        _addToUniswap();
        codec = new MockCodec(market, address(lighter));
        vault = _newVault(_addresses());
    }

    /// @dev The router and the factory of the vault know the pool of the market. Its tokens are minted
    /// to it by the tests that trade.
    function _addToUniswap() internal {
        router = MockSwapRouter(makeAddr("gedho.router"));
        MockFactory factory = MockFactory(makeAddr("gedho.factory"));
        if (address(router).code.length == 0) {
            deployCodeTo("MockSwapRouter.sol:MockSwapRouter", "", address(router));
            deployCodeTo("MockFactory.sol:MockFactory", "", address(factory));
            router.setFactory(address(factory));
        }
        router.addPool(pool);
        factory.addPool(pool);
    }

    function _newVault(VaultAddresses memory a) internal virtual returns (IVaultHarness) {
        (address extension, address windDown) = _newCode(a);
        return _proxy(address(new VaultHarness(a, extension, windDown)));
    }

    /// @dev For the proxy that is created right after them and the implementation.
    function _newCode(VaultAddresses memory a) internal returns (address, address) {
        address proxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        (vaultExtension, vaultWindDown) = _codeFor(a, proxy);
        return (vaultExtension, vaultWindDown);
    }

    /// @dev The extension and the code of the wind-down, built for `vaultAddress`.
    function _codeFor(VaultAddresses memory a, address vaultAddress)
        internal
        returns (address extension, address windDown)
    {
        extension = address(new ExtensionHarness(a, vaultAddress));
        windDown = address(new WindDownHarness(a, vaultAddress));
    }

    /// @dev The proxy of the vault, initialized with the codec in the same transaction.
    function _proxy(address implementation) internal returns (IVaultHarness) {
        bytes memory data = abi.encodeCall(IVaultMain.initialize, (address(codec)));
        return IVaultHarness(address(new ERC1967Proxy(implementation, data)));
    }

    /// @dev The proxy created right after the vault, with its implementation first. Called before the
    /// code, the implementation and the proxy of the vault are created.
    function _nextAfterVault() internal view returns (address) {
        return vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 5);
    }

    /// @dev `implementation` behind a new proxy, initialized with `data`.
    function _behindProxy(address implementation, bytes memory data) internal returns (address) {
        return address(new ERC1967Proxy(implementation, data));
    }

    function _newUsdg() internal virtual returns (MockToken) {
        return new MockToken("USDG", 6);
    }

    function _addresses() internal virtual returns (VaultAddresses memory a) {
        a.market = market;
        a.control = control;
        a.queue = makeAddr("gedho.queue");
        a.series = makeAddr("gedho.series");
        a.oracle = makeAddr("gedho.oracle");
        a.lighter = address(lighter);
        a.swapRouter = makeAddr("gedho.router");
        a.poolFactory = makeAddr("gedho.factory");
        a.positionManager = makeAddr("gedho.positions");
    }

    /// @dev Cents, as Lighter counts.
    function _setPrice(uint32 price) internal {
        feed.push(int256(uint256(price)) * 1e6);
        lighter.setPrice(terms.lighterMarket, price);
    }

    function _seed() internal {
        usdg.mint(admin, terms.seedDeposit);
        vm.startPrank(admin);
        usdg.approve(address(vault), terms.seedDeposit);
        vault.seed();
        vm.stopPrank();
        lighter.processAll();
        lighter.useMarket(vault.lighterAccount(), terms.lighterMarket);
    }
}
