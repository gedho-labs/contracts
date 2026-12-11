# Gedho contracts

The Gedho contracts on Robinhood Chain (4663). Foundry 1.10.1 and OpenZeppelin 5.7.0 (`contracts` and `contracts-upgradeable`). The core contracts sit behind UUPS proxies and can only be upgraded through a 72 hour timelock that the guardian can cancel; the guardian can pause every market.

```bash
git clone --recurse-submodules https://github.com/gedho-labs/contracts.git
cp .env.example .env
forge fmt --check && forge build && forge test
tools/check-upgrades.sh   # upgradeable contracts, after forge build
FOUNDRY_PROFILE=fork forge test   # only reads mainnet
forge script script/Deploy.s.sol --rpc-url $RPC_URL --account <name> --broadcast
node tools/deployment.mjs 4663   # deployments/4663.json from the broadcast log
```

- `src/config/RobinhoodChain.sol` (4663) and `RobinhoodTestnet.sol` (46630): the chain id and the addresses shared by every market. `Deploy.s.sol` picks the addresses from the chain id of the RPC through `MarketCheck.chain()`, and stops on any other chain (`WrongChain`) or when the addresses of that chain are still empty (`ChainNotConfigured`; the official testnet addresses are not published yet, so an install on testnet stops here). `markets/testnet/ETH.json` holds the terms of the ETH market on testnet (Lighter RH testnet market 4095); its feed and pool are still empty, and an install stops with `MarketNotConfigured` until they are filled. `markets/testnet/BTC.json` is the same for BTC (market 4096); testnet has no BTC token yet, so its asset is empty too. `markets/`: the terms of each market, including the address of its asset. Both are the source of truth; the indexer, the backend and the frontend keep copies of the addresses.
- `src/market/GedhoMarket.sol`: checks and stores the terms of one market. `script/MarketFile.sol` reads the file. `GedhoMarkets` is the on-chain list: the Admin adds a market or marks it closed; the indexer reads the contracts of each market and its FV/USDG pool from there.
- The interfaces are in `src/interfaces`, the numbers in `src/config/GedhoParameters.sol` and `markets/`.
- `node tools/check-spec.mjs` (after `forge build`): checks that the specification and the interfaces agree. The specification (with `spec/check-spec.json`, the names of its files and headings) is not published in this repository, so here the check is skipped.
- `python3 tools/model.py`, `model_edges.py`, `model_states.py`: the accounting formulas and the state machine as models.
- `src/control/`: GedhoControl (roles, pause, fee, treasury; one for all markets), `GedhoAccess` (the role and pause checks that market contracts inherit), and `GedhoUpgradeable` (the one upgrade check). The tests install the three TimelockControllers with their roles in order in `test/control/ControlSetup.sol`.
- `src/vault/`: `GedhoVault.sol`, `VaultExtension.sol` and `VaultWindDown.sol` are the three contracts of code that are deployed. GedhoVault is built in layers, three contracts of code at one address. The `Vault*` layers from `VaultBase` to `VaultStatus` are used by all three and hold only internal functions; `VaultPart` is used by VaultExtension and VaultWindDown; `VaultEntry` to `VaultMain` belong only to GedhoVault, `Extension*` only to VaultExtension, `WindDown*` only to VaultWindDown. Wind-down functions are forwarded to VaultWindDown, and other functions that GedhoVault does not have to VaultExtension, both with delegatecall. The tests use `VaultHarness.sol`, `ExtensionHarness.sol` and `WindDownHarness.sol` through the `IVaultHarness` interface; `VaultCodeSize.t.sol` measures `VaultSize.sol`, `ExtensionSize.sol`, `WindDownSize.sol` and the other deployed contracts, fails above 45 KB (46,080 bytes), and warns above 40 KB (40,960 bytes). `forge build --sizes` is not used in CI because it fails above the Ethereum limit of 24,576 bytes; Robinhood Chain allows 96 KB. The book formulas are in `src/libraries/BookMath.sol`, the entry formulas in `src/libraries/EntryMath.sol` (deployed separately).
- `src/queue/`: GedhoQueue in layers; the tests use `QueueHarness.sol`.
- `src/series/`: GedhoSeries in layers, and the Fix and Yield tokens. Token names are in `src/libraries/TokenNames.sol`.
- `test/invariant/`: random sequences. `test/market/`: the same tests for a test market with 8 decimals (`test/fixtures/TEST8.json`), and two markets at once.
- `test/mocks/`: mock Lighter, Chainlink, pool, router and reporter. `test/reference/`: reference calculations to compare with the contracts. `test/scenario/`: every state of positions, reports and statuses; start from `Environment.sol`.
- `test/fork/`: suites named `*Fork*`, which only run in the `fork` profile.
- `abi/`: the ABIs of the contracts that programs and apps read or call, from `node tools/export-abi.mjs` (CI fails when they fall behind). The vault ABI is GedhoVault + VaultExtension + VaultWindDown. `tools/contracts-ts.mjs` turns them into TypeScript.
- `deployments/<chainId>.json`: the addresses of one install and the block of GedhoControl, written by `node tools/deployment.mjs <chainId>` from the broadcast log of `Deploy.s.sol`; a log that is not finished (transactions not mined yet) is refused. The next market install adds the market to the same file. A market installed by someone other than the Admin is recorded as `"registered": false` until the Admin adds it to GedhoMarkets; after that, change the value to `true`. A local fork uses the same chain id, so use `--local` (`deployments/local/`, not committed; it builds on the local file or the real file, whichever holds the GedhoControl the run used, so a fork can add markets to a real install) and do not commit `broadcast/` from a fork; without `--local`, receipts without `l1BlockNumber` (Anvil receipts) are refused. Env values for each program: `node tools/deployment-env.mjs <indexer|backend|frontend> <file> [--rewards <rewards file>] [--write <env file>]` (without `--write` they are only printed; with `--write` old lines of the same variables are removed and the new values are put at the end of the file; values over more than one line are not supported).
- RPC blocked by DNS: `node tools/rpc-proxy.mjs`, then `RPC_URL=http://127.0.0.1:8545`.
- Private keys never go into the repository. Use `cast wallet import`.

## License

The contracts are licensed under the Business Source License 1.1 (`BUSL-1.1`), see [LICENSE](LICENSE). On 2030-12-11 the license changes to GPL-2.0-or-later.
