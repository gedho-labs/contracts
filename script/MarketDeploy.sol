// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {LighterCodec} from "../src/codec/LighterCodec.sol";
import {GedhoParameters as P} from "../src/config/GedhoParameters.sol";
import {IGedhoControl} from "../src/interfaces/IGedhoControl.sol";
import {IGedhoMarkets} from "../src/interfaces/IGedhoMarkets.sol";
import {IGedhoQueue} from "../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault, IVaultMain} from "../src/interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../src/interfaces/ILighterCodec.sol";
import {IReportOracle} from "../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../src/interfaces/IZkLighter.sol";
import {GedhoMarket} from "../src/market/GedhoMarket.sol";
import {ReportOracle} from "../src/oracle/ReportOracle.sol";
import {GedhoQueue} from "../src/queue/GedhoQueue.sol";
import {GedhoSeries} from "../src/series/GedhoSeries.sol";
import {MarketTerms} from "../src/types/MarketTerms.sol";
import {QueueAddresses} from "../src/types/QueueState.sol";
import {VaultAddresses} from "../src/types/VaultState.sol";
import {GedhoVault} from "../src/vault/GedhoVault.sol";
import {VaultExtension} from "../src/vault/VaultExtension.sol";
import {VaultWindDown} from "../src/vault/VaultWindDown.sol";
import {GedhoZap} from "../src/zap/GedhoZap.sol";

/// @notice Deploys one market from its terms. Proxy addresses are computed first so VaultExtension
/// and VaultWindDown are built for the vault, and every UUPS proxy is initialized in the same
/// transaction that creates it.
library MarketDeploy {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Chain {
        address usdg;
        address lighter;
        address swapRouter;
        address poolFactory;
        address positionManager;
    }

    struct Deployment {
        IGedhoMarkets.Set set;
        address extension;
        address windDown;
    }

    /// @param deployer Account that creates the contracts. In `forge script` this is the signer,
    /// not the ephemeral script contract.
    function deploy(
        IGedhoControl control,
        MarketTerms memory terms,
        Chain memory chain,
        address secondReporter,
        address deployer
    ) internal returns (Deployment memory d) {
        GedhoMarket market = new GedhoMarket(terms, chain.usdg);
        address codecImpl = address(new LighterCodec(market, chain.lighter, control));
        address codec = _proxy(codecImpl, abi.encodeCall(ILighterCodec.initialize, ()));

        uint64 n = uint64(VM.getNonce(deployer));
        // Extension, wind-down, queue and series code, vault code, vault proxy, then the oracle (it
        // reads the vault), then the remaining proxies.
        address vaultProxy = VM.computeCreateAddress(deployer, n + 5);
        address oracleProxy = VM.computeCreateAddress(deployer, n + 7);
        address queueProxy = VM.computeCreateAddress(deployer, n + 8);
        address seriesProxy = VM.computeCreateAddress(deployer, n + 9);

        VaultAddresses memory a = VaultAddresses({
            market: market,
            control: control,
            queue: queueProxy,
            series: seriesProxy,
            oracle: oracleProxy,
            lighter: chain.lighter,
            swapRouter: chain.swapRouter,
            poolFactory: chain.poolFactory,
            positionManager: chain.positionManager
        });
        d.extension = address(new VaultExtension(a, vaultProxy));
        d.windDown = address(new VaultWindDown(a, vaultProxy));

        QueueAddresses memory q = QueueAddresses({
            market: market,
            control: control,
            vault: IGedhoVault(vaultProxy),
            series: IGedhoSeries(seriesProxy),
            oracle: IReportOracle(oracleProxy),
            lighter: IZkLighter(chain.lighter),
            swapRouter: chain.swapRouter,
            poolFactory: chain.poolFactory
        });
        address queueImpl = address(new GedhoQueue(q));
        address seriesImpl = address(
            new GedhoSeries(
                control,
                IGedhoVault(vaultProxy),
                IGedhoQueue(queueProxy),
                IReportOracle(oracleProxy),
                IZkLighter(chain.lighter),
                IERC20(chain.usdg),
                P.SERIES_LENGTH
            )
        );
        address vaultImpl = address(new GedhoVault(a, d.extension, d.windDown));
        require(_proxy(vaultImpl, abi.encodeCall(IVaultMain.initialize, (codec))) == vaultProxy);

        address oracleImpl = address(new ReportOracle(IGedhoVault(vaultProxy), control));
        require(
            _proxy(oracleImpl, abi.encodeCall(IReportOracle.initialize, (secondReporter)))
                == oracleProxy
        );
        require(_proxy(queueImpl, abi.encodeCall(IGedhoQueue.initialize, ())) == queueProxy);
        require(_proxy(seriesImpl, abi.encodeCall(IGedhoSeries.initialize, ())) == seriesProxy);

        d.set = IGedhoMarkets.Set({
            market: address(market),
            vault: vaultProxy,
            queue: queueProxy,
            series: seriesProxy,
            oracle: oracleProxy,
            codec: codec,
            zap: address(
                new GedhoZap(
                    market,
                    IGedhoVault(vaultProxy),
                    IGedhoQueue(queueProxy),
                    IGedhoSeries(seriesProxy),
                    chain.swapRouter,
                    chain.poolFactory
                )
            )
        });
    }

    function _proxy(address implementation, bytes memory data) private returns (address) {
        return address(new ERC1967Proxy(implementation, data));
    }
}
