// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {ControlDeploy} from "../../script/ControlDeploy.sol";
import {MarketCheck} from "../../script/MarketCheck.sol";
import {MarketDeploy} from "../../script/MarketDeploy.sol";
import {MarketFile} from "../../script/MarketFile.sol";
import {LighterCodec} from "../../src/codec/LighterCodec.sol";
import {IGedhoMarkets} from "../../src/interfaces/IGedhoMarkets.sol";
import {IGedhoVault, IVaultErrors, IVaultMain} from "../../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../../src/interfaces/ILighterCodec.sol";
import {MarketTerms} from "../../src/types/MarketTerms.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {GedhoVault} from "../../src/vault/GedhoVault.sol";
import {VaultExtension} from "../../src/vault/VaultExtension.sol";
import {VaultWindDown} from "../../src/vault/VaultWindDown.sol";
import {MarketSetup} from "../market/MarketSetup.sol";
import {MockFactory} from "../mocks/MockFactory.sol";
import {MockLighter} from "../mocks/MockLighter.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {MockToken} from "../mocks/MockToken.sol";

contract MarketDeployTest is MarketSetup {
    address internal reporter = makeAddr("gedho.secondReporter");
    address internal positions = makeAddr("gedho.positions");
    MockLighter internal lighter;
    MockSwapRouter internal router;
    MockFactory internal factory;
    ControlDeploy.Deployment internal proto;

    function setUp() public {
        vm.warp(1_796_000_400);
        usdg = new MockToken("USDG", 6);
        _prepareTerms(usdg, 1600e8);
        lighter = new MockLighter(usdg);
        router = new MockSwapRouter();
        factory = new MockFactory();
        router.setFactory(address(factory));
        router.addPool(pool);
        factory.addPool(pool);
        proto = ControlDeploy.deploy(admin, guardian, treasury, FEE, address(this));
    }

    function test_installsWithoutRegisteringThenAdminAdds() public {
        MarketDeploy.Deployment memory d = _install();
        assertEq(proto.markets.count(), 0);
        vm.prank(admin);
        uint256 id = proto.markets.add(d.set);
        assertEq(id, 1);
        assertEq(IGedhoVault(d.set.vault).market().label(), "ETH");
        assertEq(ILighterCodec(d.set.codec).market().label(), "ETH");
        assertEq(proto.markets.sharePool(1), address(0));
    }

    function test_installFromAWallet() public {
        uint256 pk = 0xA11CE;
        address wallet = vm.addr(pk);
        vm.deal(wallet, 100 ether);
        vm.startBroadcast(pk);
        ControlDeploy.Deployment memory fromWallet =
            ControlDeploy.deploy(admin, guardian, treasury, FEE, wallet);
        MarketDeploy.Deployment memory d =
            MarketDeploy.deploy(fromWallet.control, terms, _chain(), reporter, wallet);
        vm.stopBroadcast();
        vm.prank(admin);
        fromWallet.markets.add(d.set);
        assertEq(fromWallet.markets.count(), 1);
        assertEq(IGedhoVault(d.set.vault).market().label(), "ETH");
    }

    function test_secondFileInstallsWithoutChangingCode() public {
        MarketDeploy.Deployment memory first = _install();
        vm.prank(admin);
        proto.markets.add(first.set);

        isTest8 = true;
        _prepareTerms(usdg, 1600e8);
        router.addPool(pool);
        factory.addPool(pool);
        MarketDeploy.Deployment memory second = _install();
        vm.prank(admin);
        proto.markets.add(second.set);
        assertEq(proto.markets.count(), 2);
        assertEq(proto.markets.idOf("ETH"), 1);
        assertEq(proto.markets.idOf("TST"), 2);
        assertTrue(first.set.vault != second.set.vault);
    }

    function test_duplicateActiveLabelIsRejected() public {
        MarketDeploy.Deployment memory first = _install();
        vm.prank(admin);
        proto.markets.add(first.set);
        MarketDeploy.Deployment memory again = _install();
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IGedhoMarkets.LabelTaken.selector, "ETH"));
        proto.markets.add(again.set);
    }

    function test_wrongExtensionIsRejected() public {
        MarketDeploy.Deployment memory d = _install();
        VaultAddresses memory a = _addressesOf(d);
        address extension = address(new VaultExtension(a, makeAddr("gedho.otherVault")));
        address impl = address(new GedhoVault(a, extension, d.windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongExtension.selector, extension));
        new ERC1967Proxy(impl, abi.encodeCall(IVaultMain.initialize, (d.set.codec)));
    }

    function test_wrongWindDownIsRejected() public {
        MarketDeploy.Deployment memory d = _install();
        VaultAddresses memory a = _addressesOf(d);
        address proxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        address extension = address(new VaultExtension(a, proxy));
        address windDown = address(new VaultWindDown(a, makeAddr("gedho.otherVault")));
        address impl = address(new GedhoVault(a, extension, windDown));
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.WrongExtension.selector, windDown));
        new ERC1967Proxy(impl, abi.encodeCall(IVaultMain.initialize, (d.set.codec)));
    }

    function test_emptyProxyInitReverts() public {
        address impl = address(
            new LighterCodec(
                IGedhoVault(_install().set.vault).market(), address(lighter), proto.control
            )
        );
        vm.expectRevert(ERC1967Proxy.ERC1967ProxyUninitialized.selector);
        new ERC1967Proxy(impl, "");
    }

    function test_lighterDecimalsMustAddToSix() public {
        terms.lighterPriceDecimals = 1;
        vm.expectRevert(MarketCheck.WrongLighter.selector);
        this.requireLighter(
            terms,
            MarketCheck.LighterBook({
                marketId: 0, sizeDecimals: 4, priceDecimals: 2, maintenanceMarginBps: 120
            })
        );
    }

    function test_maintenanceMarginMustMatchLighter() public {
        MarketTerms memory t = MarketFile.read("markets/ETH.json");
        MarketCheck.LighterBook memory book = MarketCheck.LighterBook({
            marketId: 0, sizeDecimals: 4, priceDecimals: 2, maintenanceMarginBps: 120
        });
        this.requireLighter(t, book);
        book.maintenanceMarginBps = 121;
        vm.expectRevert(MarketCheck.WrongLighter.selector);
        this.requireLighter(t, book);
    }

    function requireLighter(MarketTerms memory t, MarketCheck.LighterBook memory book)
        external
        pure
    {
        MarketCheck.requireLighter(t, book);
    }

    function test_fileMustMatchLighterBook() public view {
        MarketCheck.requireLighter(
            MarketFile.read("markets/ETH.json"),
            MarketCheck.LighterBook({
                marketId: 0, sizeDecimals: 4, priceDecimals: 2, maintenanceMarginBps: 120
            })
        );
    }

    function _install() private returns (MarketDeploy.Deployment memory) {
        return MarketDeploy.deploy(proto.control, terms, _chain(), reporter, address(this));
    }

    function _chain() private view returns (MarketDeploy.Chain memory chain) {
        chain.usdg = address(usdg);
        chain.lighter = address(lighter);
        chain.swapRouter = address(router);
        chain.poolFactory = address(factory);
        chain.positionManager = positions;
    }

    function _addressesOf(MarketDeploy.Deployment memory d)
        private
        view
        returns (VaultAddresses memory a)
    {
        a.market = IGedhoVault(d.set.vault).market();
        a.control = proto.control;
        a.queue = d.set.queue;
        a.series = d.set.series;
        a.oracle = d.set.oracle;
        a.lighter = address(lighter);
        a.swapRouter = address(router);
        a.poolFactory = address(factory);
        a.positionManager = positions;
    }
}
