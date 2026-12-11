// Writes the ABI of every Gedho contract that programs and the app read or call to abi/<Name>.json.
// The files are committed: the indexer, the backend and the frontend build their TypeScript from
// them (tools/contracts-ts.mjs), so they never need to compile the contracts.
//
//   node tools/export-abi.mjs           build, then write abi/
//   node tools/export-abi.mjs --check   build, then fail when abi/ differs from the build
//
// The vault proxy runs the code of GedhoVault, and of VaultExtension and VaultWindDown through
// its fallback, so its ABI joins the three.

import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("..", import.meta.url));
const ABI_DIR = join(ROOT, "abi");

/** Name of the ABI file, and the artifacts (file/contract) it joins. */
export const CONTRACTS = {
  GedhoControl: ["GedhoControl.sol/GedhoControl"],
  GedhoMarkets: ["GedhoMarkets.sol/GedhoMarkets"],
  GedhoMarket: ["GedhoMarket.sol/GedhoMarket"],
  GedhoVault: [
    "GedhoVault.sol/GedhoVault",
    "VaultExtension.sol/VaultExtension",
    "VaultWindDown.sol/VaultWindDown",
  ],
  GedhoQueue: ["GedhoQueue.sol/GedhoQueue"],
  GedhoSeries: ["GedhoSeries.sol/GedhoSeries"],
  SeriesToken: ["SeriesToken.sol/SeriesToken"],
  ReportOracle: ["ReportOracle.sol/ReportOracle"],
  LighterCodec: ["LighterCodec.sol/LighterCodec"],
  GedhoZap: ["GedhoZap.sol/GedhoZap"],
  TimelockController: ["TimelockController.sol/TimelockController"],
};

/** Canonical type of an ABI parameter, with tuples spelled out. */
function typeOf(param) {
  if (!param.type.startsWith("tuple")) return param.type;
  return `(${param.components.map(typeOf).join(",")})${param.type.slice("tuple".length)}`;
}

/** Key of an ABI item: two items with the same key are the same function, event or error. */
function keyOf(item) {
  if (item.type === "fallback" || item.type === "receive") return item.type;
  return `${item.type} ${item.name}(${item.inputs.map(typeOf).join(",")})`;
}

/** What decides how an item is called or decoded: types, mutability and indexed flags, no names. */
function shapeOf(item) {
  const params = (list = []) => list.map((p) => `${typeOf(p)}${p.indexed ? " indexed" : ""}`);
  return JSON.stringify([keyOf(item), params(item.outputs), params(item.inputs), item.stateMutability, item.anonymous]);
}

/**
 * Joins the ABIs of contracts that answer at one address. An item found in several must have the
 * same shape in each; the first contract's copy is kept, so names come from the main code.
 */
export function joinAbis(abis) {
  const byKey = new Map();
  for (const abi of abis) {
    for (const item of abi) {
      if (item.type === "constructor") continue;
      const key = keyOf(item);
      const known = byKey.get(key);
      if (!known) byKey.set(key, item);
      else if (shapeOf(known) !== shapeOf(item)) throw new Error(`${key} differs between the joined contracts`);
    }
  }
  return [...byKey.entries()].sort(([a], [b]) => (a < b ? -1 : 1)).map(([, item]) => item);
}

function readArtifact(path) {
  const file = join(ROOT, "out", `${path}.json`);
  if (!existsSync(file)) throw new Error(`${file} is missing: run forge build`);
  return JSON.parse(readFileSync(file, "utf8")).abi;
}

/** The file of every contract, as written to abi/. */
export function render() {
  return Object.fromEntries(
    Object.entries(CONTRACTS).map(([name, paths]) => [
      `${name}.json`,
      `${JSON.stringify(joinAbis(paths.map(readArtifact)), null, 2)}\n`,
    ]),
  );
}

function main() {
  const check = process.argv.includes("--check");
  try {
    execFileSync("forge", ["build"], { cwd: ROOT, stdio: "pipe" });
  } catch (error) {
    process.stderr.write(error.stderr ?? String(error));
    process.exit(1);
  }
  const files = render();
  // Consumers read every .json file of abi/.
  const present = existsSync(ABI_DIR) ? readdirSync(ABI_DIR).filter((f) => f.endsWith(".json")) : [];

  if (check) {
    const stale = [
      ...Object.keys(files).filter(
        (file) => !present.includes(file) || readFileSync(join(ABI_DIR, file), "utf8") !== files[file],
      ),
      ...present.filter((file) => !(file in files)),
    ];
    if (stale.length) {
      console.error(`abi/ is behind the contracts: ${stale.join(", ")}. Run node tools/export-abi.mjs`);
      process.exit(1);
    }
    console.log("abi/ matches the contracts");
    return;
  }

  mkdirSync(ABI_DIR, { recursive: true });
  for (const file of present) if (!(file in files)) rmSync(join(ABI_DIR, file));
  for (const [file, body] of Object.entries(files)) writeFileSync(join(ABI_DIR, file), body);
  console.log(`Wrote ${Object.keys(files).length} files to abi/`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
