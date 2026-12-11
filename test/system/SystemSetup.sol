// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault, IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {GedhoMarket} from "../../src/market/GedhoMarket.sol";
import {ReportOracle} from "../../src/oracle/ReportOracle.sol";
import {QueueAddresses} from "../../src/types/QueueState.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockCodec} from "../mocks/MockCodec.sol";
import {MockFactory} from "../mocks/MockFactory.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockReporter} from "../mocks/MockReporter.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {QueueHarness} from "../queue/QueueHarness.sol";
import {SeriesHarness} from "../series/SeriesHarness.sol";
import {ExtensionSize} from "../vault/ExtensionSize.sol";
import {VaultSize} from "../vault/VaultSize.sol";
import {WindDownSize} from "../vault/WindDownSize.sol";

/// @notice Every contract of one market as it is deployed, without functions for tests: the vault with its
/// two other contracts of code, the queue, the series and the oracle, each behind its proxy. Lighter,
/// Chainlink and Uniswap are mocks. Two reporters read the mock Lighter; the first is the operator.
abstract contract SystemSetup is MarketSetup {
    /// @dev 1 January 2027, 00:00 UTC.
    uint64 internal constant START = 1_798_761_600;
    uint8 internal constant OPERATOR_SLOT = 4;

    MockLighter internal lighter;
    MockSwapRouter internal router;
    MockCodec internal codec;
    GedhoMarket internal market;
    IGedhoVault internal vault;
    address internal extension;
    address internal windDown;
    ReportOracle internal oracle;
    QueueHarness internal queue;
    SeriesHarness internal series;
    MockReporter internal operator;
    MockReporter internal reporter;

    function setUp() public virtual {
        vm.warp(START);
        _deployControl();
        MockToken usdg_ = new MockToken("USDG", 6);
        lighter = new MockLighter(usdg_);
        usdg_.mint(address(lighter), 1e15);
        _prepareTerms(usdg_, uint256(_startPrice()) * 1e6);
        market = _newMarket();
        lighter.addMarket(terms.lighterMarket, terms.maintenanceMarginBps);
        lighter.setPrice(terms.lighterMarket, _startPrice());
        _addUniswap();
        codec = new MockCodec(market, address(lighter));
        _deployMarket();
    }

    /// @dev The pool of the market is deep enough for every trade of the vault.
    function _addUniswap() private {
        router = new MockSwapRouter();
        MockFactory factory = new MockFactory();
        router.setFactory(address(factory));
        router.addPool(pool);
        factory.addPool(pool);
        pool.setLiquidity(1e24);
        usdg.mint(address(pool), 1e15);
        asset.mint(address(pool), 1e27);
    }

    /// @dev Proxies are created in this order: vault, oracle, queue, series. Each after its implementation.
    function _deployMarket() private {
        uint256 nonce = vm.getNonce(address(this)) + 2;
        address vaultProxy = vm.computeCreateAddress(address(this), nonce + 3);
        operator = new MockReporter(lighter, feed, vaultProxy);
        reporter = new MockReporter(lighter, feed, vaultProxy);

        address oracleProxy = vm.computeCreateAddress(address(this), nonce + 5);
        address queueProxy = vm.computeCreateAddress(address(this), nonce + 7);
        address seriesProxy = vm.computeCreateAddress(address(this), nonce + 9);

        VaultAddresses memory a;
        a.market = market;
        a.control = control;
        a.queue = queueProxy;
        a.series = seriesProxy;
        a.oracle = oracleProxy;
        a.lighter = address(lighter);
        a.swapRouter = address(router);
        a.poolFactory = router.factory();
        a.positionManager = makeAddr("gedho.positions");

        extension = address(new ExtensionSize(a, vaultProxy));
        windDown = address(new WindDownSize(a, vaultProxy));
        address implementation = address(new VaultSize(a, extension, windDown));
        vault = IGedhoVault(
            _proxy(implementation, abi.encodeCall(IVaultMain.initialize, (address(codec))))
        );

        implementation = address(new ReportOracle(vault, control));
        oracle = ReportOracle(
            _proxy(implementation, abi.encodeCall(IReportOracle.initialize, (address(reporter))))
        );

        implementation = address(
            new QueueHarness(
                QueueAddresses(
                    market,
                    control,
                    vault,
                    IGedhoSeries(seriesProxy),
                    IReportOracle(oracleProxy),
                    IZkLighter(address(lighter)),
                    address(router),
                    router.factory()
                )
            )
        );
        queue = QueueHarness(_proxy(implementation, abi.encodeCall(IGedhoQueue.initialize, ())));

        implementation = address(
            new SeriesHarness(
                control,
                vault,
                IGedhoQueue(queueProxy),
                IReportOracle(oracleProxy),
                IZkLighter(address(lighter)),
                usdg,
                _seriesLength()
            )
        );
        series = SeriesHarness(_proxy(implementation, abi.encodeCall(IGedhoSeries.initialize, ())));

        assertEq(address(vault), vaultProxy, "vault");
        assertEq(address(oracle), oracleProxy, "oracle");
        assertEq(address(queue), queueProxy, "queue");
        assertEq(address(series), seriesProxy, "series");
    }

    /// @dev Price of the asset in cents, as Lighter counts.
    function _startPrice() internal view virtual returns (uint32) {
        return 300_000;
    }

    function _seriesLength() internal pure virtual returns (uint256) {
        return 30 days;
    }

    function _proxy(address implementation, bytes memory data) private returns (address) {
        return address(new ERC1967Proxy(implementation, data));
    }
}
