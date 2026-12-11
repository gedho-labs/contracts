// Writes the deployment file of a chain from the broadcast log of script/Deploy.s.sol: the addresses
// the script returned, and the block of GedhoControl from the receipts. An install that adds a
// market to an existing GedhoControl keeps the file and adds the market to it.
//
//   node tools/deployment.mjs <chainId>           writes deployments/<chainId>.json
//   node tools/deployment.mjs <chainId> --local   writes deployments/local/<chainId>.json
//
// Use --local for an install on a local fork: it has the chain id of the chain it forks, and its
// file must not replace the real one. deployments/local/ is not committed. Without --local the
// receipts must be those of Robinhood Chain (Arbitrum receipts carry l1BlockNumber, a fork's do
// not). With --local the base is whichever of the local and the real file holds the GedhoControl
// the run used, so a fork can add a market to the real install; a run that made a new GedhoControl
// starts a new file. The tool warns when the file it writes over held markets it does not keep.
//
// A market is `registered` when the run added it to GedhoMarkets, which it does only when the
// signer is Admin. Otherwise Admin adds it later: then set `registered` to true in the file.

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("..", import.meta.url));

/** Fields of IGedhoMarkets.Set, in their order. */
const SET_FIELDS = ["market", "vault", "queue", "series", "oracle", "codec", "zap"];
const ADDRESS = /^0x[0-9a-fA-F]{40}$/;

function address(value, name) {
  if (!ADDRESS.test(value ?? "")) throw new Error(`${name} is not an address: ${value}`);
  return value;
}

const same = (a, b) => a?.toLowerCase() === b?.toLowerCase();

/** The deployment file after the broadcast `run`, given the file before it (or undefined). */
export function nextDeployment(run, previous, { local = false } = {}) {
  // Forge writes the returned addresses from the simulation, before anything is mined.
  if ((run.pending ?? []).length || run.receipts.length !== run.transactions.length) {
    throw new Error(
      `the run is not complete: ${run.receipts.length} of ${run.transactions.length} transactions mined`,
    );
  }
  const failed = run.receipts.filter((receipt) => receipt.status !== "0x1");
  if (failed.length) throw new Error(`${failed.length} transactions of the run failed`);
  if (!local && run.receipts.some((receipt) => receipt.l1BlockNumber === undefined)) {
    throw new Error("the receipts are not of Robinhood Chain: for a local fork, use --local");
  }
  const value = (name) => {
    if (!(name in run.returns)) throw new Error(`the run returned no ${name}`);
    return run.returns[name].value;
  };

  const control = address(value("control"), "control");
  const markets = address(value("markets"), "markets");
  const created = run.receipts.find((receipt) => same(receipt.contractAddress, control));
  let startBlock;
  if (created) {
    startBlock = Number(BigInt(created.blockNumber));
  } else if (same(previous?.control, control)) {
    if (!same(previous.markets, markets)) {
      throw new Error(`the run used GedhoMarkets ${markets}, the file holds ${previous.markets}`);
    }
    startBlock = previous.startBlock;
  } else {
    throw new Error("the run used a GedhoControl that the deployment file does not hold");
  }

  // Forge writes a returned struct as "(a, b, ...)".
  const parts = value("set").replace(/^\(|\)$/g, "").split(",").map((part) => part.trim());
  if (parts.length !== SET_FIELDS.length) throw new Error(`set has ${parts.length} fields`);
  const set = { label: value("label") };
  SET_FIELDS.forEach((field, i) => (set[field] = address(parts[i], field)));
  set.registered = String(value("registered")) === "true";

  // A label installed again replaces its market in place.
  const sets = created ? [] : [...(previous?.sets ?? [])];
  const at = sets.findIndex((s) => s.label === set.label);
  if (at === -1) sets.push(set);
  else sets[at] = set;

  return {
    chainId: Number(run.chain),
    startBlock,
    control,
    markets,
    timelock24: address(value("timelock24"), "timelock24"),
    timelock72: address(value("timelock72"), "timelock72"),
    timelock7d: address(value("timelock7d"), "timelock7d"),
    sets,
  };
}

function main() {
  const [chainId, flag] = process.argv.slice(2);
  if (!/^\d+$/.test(chainId ?? "") || (flag !== undefined && flag !== "--local")) {
    console.error("Usage: node tools/deployment.mjs <chainId> [--local]");
    process.exit(1);
  }
  const local = flag === "--local";
  const log = join(ROOT, "broadcast/Deploy.s.sol", chainId, "run-latest.json");
  const real = join(ROOT, "deployments", `${chainId}.json`);
  const out = local ? join(ROOT, "deployments/local", `${chainId}.json`) : real;
  const run = JSON.parse(readFileSync(log, "utf8"));
  if (String(run.chain) !== chainId) throw new Error(`${log} is of chain ${run.chain}`);
  // With --local, the file that holds the GedhoControl the run used: an earlier fork install, or the
  // real one when the fork adds a market to it.
  const control = run.returns?.control?.value?.toLowerCase();
  const files = [out, ...(local ? [real] : [])]
    .filter((file) => existsSync(file))
    .map((file) => ({ file, deployment: JSON.parse(readFileSync(file, "utf8")) }));
  const base = files.find((f) => f.deployment.control?.toLowerCase() === control) ?? files[0];
  const deployment = nextDeployment(run, base?.deployment, { local });
  // The file written over loses its markets when it held another install.
  const before = files.find((f) => f.file === out)?.deployment;
  const lost = (before?.sets ?? []).filter(
    (s) =>
      before.control?.toLowerCase() !== control ||
      !deployment.sets.some((d) => d.label === s.label),
  );
  if (lost.length) {
    console.warn(`${out} held another install: ${lost.map((s) => s.label).join(", ")} not kept.`);
  }
  mkdirSync(dirname(out), { recursive: true });
  writeFileSync(out, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(`Wrote ${out}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
