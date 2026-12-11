#!/usr/bin/env node
// Checks that the specification and the interfaces agree. Run after `forge build`.
//
//  - every function that changes state is in the access table, and no other name is;
//  - every function of the vault is in the table of its three contracts of code, in its part;
//  - every event is in the event list, and no other name is;
//  - every error has a @notice;
//  - every invariant names functions that exist;
//  - every code name in the specification is a name of the code.
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");

// The specification is private. Without it there is nothing to compare, so the check is skipped.
if (!existsSync(join(root, "spec"))) {
  console.log("spec/ not found: check skipped");
  process.exit(0);
}
// The names of the files and headings of the specification, and its own names, are kept with it.
if (!existsSync(join(root, "spec", "check-spec.json"))) {
  console.error("spec/check-spec.json not found: it names the files and headings to check");
  process.exit(1);
}
const layout = JSON.parse(readFileSync(join(root, "spec", "check-spec.json"), "utf8"));

const contracts = {
  GedhoControl: "IGedhoControl",
  GedhoMarkets: "IGedhoMarkets",
  GedhoMarket: "IGedhoMarket",
  GedhoVault: "IGedhoVault",
  GedhoQueue: "IGedhoQueue",
  GedhoSeries: "IGedhoSeries",
  ISeriesToken: "ISeriesToken",
  ReportOracle: "IReportOracle",
  LighterCodec: "ILighterCodec",
  GedhoZap: "IGedhoZap",
};
// Behind a UUPS proxy: OpenZeppelin adds `upgradeToAndCall`, which is not in the interfaces.
const upgradeable = new Set([
  "GedhoControl",
  "GedhoVault",
  "GedhoQueue",
  "GedhoSeries",
  "ReportOracle",
  "LighterCodec",
]);
const required = [
  ...Array.from({ length: 11 }, (_, i) => `I${i + 1}`),
  ...Array.from({ length: 6 }, (_, i) => `T${i + 1}`),
];
// Owners of events that several contracts share.
const sharedOwners = new Set(["Vault, Oracle"]);
// Names in the specification that are formulas, or belong to others.
const otherNames = new Set(
  ("a b e q k x y v fix I I0 S S0 N NAV P B F r c f f_v dq dK A V qt et qx ex ETH L m K " +
    layout.otherNames +
    " min max Swap commitBatch desertexit approvedUpgradeNoticePeriod onlyActive VK_DOMAIN_SIZE updateStateRoot isReadyForUpgrade " +
    "total_asset_value unrealized_pnl position_value collateral position updatedAt "  +
    "upgradeToAndCall CallScheduled CallExecuted Cancelled Upgraded transfer transferFrom approve permit DOMAIN_SEPARATOR Transfer fill reduce_only f323a76 Pr Sr").split(" "),
);
// ERC-20 events are described in prose, not in the list.
const tokenEvents = new Set(["Transfer", "Approval"]);

const problems = [];
const fail = (text) => problems.push(text);
const spec = (name) => readFileSync(join(root, "spec", name), "utf8");
const artifact = (name) =>
  JSON.parse(readFileSync(join(root, "out", `${name}.sol`, `${name}.json`), "utf8"));

const artifacts = Object.fromEntries(
  Object.entries(contracts).map(([contract, name]) => [contract, artifact(name)]),
);
const names = (contract, type, keep = () => true) =>
  new Set(artifacts[contract].abi.filter((x) => x.type === type && keep(x)).map((x) => x.name));
const changesState = (x) => x.stateMutability !== "view" && x.stateMutability !== "pure";

const rows = (text) =>
  text
    .split("\n")
    .filter((line) => line.startsWith("|") && !/^\|[\s|:-]+$/.test(line))
    .map((line) => line.split("|").slice(1, -1).map((cell) => cell.trim()));
const quoted = (cell) => [...cell.matchAll(/`([A-Za-z]\w*)(?:\([^`]*\))?`/g)].map((m) => m[1]);
const compare = (what, expected, found) => {
  for (const name of expected) if (!found.has(name)) fail(`${what}: ${name} is missing`);
  for (const name of found) if (!expected.has(name)) fail(`${what}: ${name} does not exist`);
};

const access = {};
let section = "";
for (const line of spec(layout.access).split("\n")) {
  if (line.startsWith("## ")) section = line.slice(3).trim();
  else if (contracts[section]) (access[section] ??= []).push(line);
}
for (const contract of Object.keys(contracts)) {
  const expected = names(contract, "function", changesState);
  if (upgradeable.has(contract)) expected.add("upgradeToAndCall");
  const listed = rows((access[contract] ?? []).join("\n"))
    .slice(1)
    .flatMap((cells) => quoted(cells[0]));
  for (const name of listed)
    if (listed.indexOf(name) !== listed.lastIndexOf(name)) fail(`access ${contract}: ${name} twice`);
  compare(`access ${contract}`, expected, new Set(listed));
}

// The three contracts of the code of the vault: the table names every function of each part once. The
// token of the vault is described in prose.
const fileArtifact = (file, name) =>
  JSON.parse(readFileSync(join(root, "out", file, `${name}.json`), "utf8"));
const functionsOf = (json) => new Set(json.abi.filter((x) => x.type === "function").map((x) => x.name));
const tokenFunctions = new Set([
  ...functionsOf(fileArtifact("IERC20Metadata.sol", "IERC20Metadata")),
  ...functionsOf(fileArtifact("IERC20Permit.sol", "IERC20Permit")),
]);
const parts = {
  GedhoVault: functionsOf(fileArtifact("IGedhoVault.sol", "IVaultMain")),
  VaultExtension: functionsOf(fileArtifact("IGedhoVault.sol", "IVaultExtension")),
  VaultWindDown: functionsOf(fileArtifact("IGedhoVault.sol", "IVaultWindDown")),
};
const partRows = rows(spec(layout.parts.file).split(layout.parts.heading)[1] ?? "").filter(
  (cells) => parts[cells[0]],
);
const listedParts = {};
for (const [part, cell] of partRows) (listedParts[part] ??= []).push(...quoted(cell));
for (const [part, found] of Object.entries(parts)) {
  const listed = listedParts[part] ?? [];
  for (const name of listed)
    if (listed.indexOf(name) !== listed.lastIndexOf(name)) fail(`parts ${part}: ${name} twice`);
  compare(`parts ${part}`, new Set([...found].filter((n) => !tokenFunctions.has(n))), new Set(listed));
}

const allEvents = new Set(
  Object.keys(contracts).flatMap((c) => [...names(c, "event")].filter((n) => !tokenEvents.has(n))),
);
const eventRows = rows(spec(layout.events.file).split(layout.events.heading)[1] ?? "").slice(1);
compare("events", allEvents, new Set(eventRows.flatMap((cells) => quoted(cells[1]))));
for (const [owner, cell] of eventRows) {
  if (!contracts[owner]) {
    if (!sharedOwners.has(owner)) fail(`events: unknown contract ${owner}`);
    continue;
  }
  for (const name of quoted(cell))
    if (!names(owner, "event").has(name)) fail(`events: ${owner} has no ${name}`);
}

for (const contract of Object.keys(contracts)) {
  // Forge drops the errors from `metadata`, but keeps them in `rawMetadata`.
  const notices = JSON.parse(artifacts[contract].rawMetadata).output.userdoc.errors ?? {};
  for (const error of artifacts[contract].abi.filter((x) => x.type === "error")) {
    const documented = Object.keys(notices).some((key) => key.startsWith(`${error.name}(`));
    if (!documented) fail(`errors ${contract}: ${error.name} has no @notice`);
  }
}

const guarded = new Map();
// Views that state an invariant themselves. Everything else that guards one changes state.
const guardingViews = new Set(["nav", "equity", "packValues", "simulateReport"]);
for (const cells of rows(spec(layout.invariants))) {
  if (!/^[IT]\d+$/.test(cells[0])) continue;
  const cell = cells[2];
  const listed = [...cell.matchAll(/`(\w+)\.(\w+)`/g)].map((m) => [m[1], m[2]]);
  if (listed.length === 0) fail(`invariant ${cells[0]}: no function`);
  for (const [contract, name] of listed)
    if (
      !contracts[contract] ||
      !(guardingViews.has(name) ? names(contract, "function") : names(contract, "function", changesState)).has(name)
    )
      fail(`invariant ${cells[0]}: ${contract}.${name} does not exist`);
  guarded.set(cells[0], listed.length);
}
for (const rule of required) if (!guarded.has(rule)) fail(`rule ${rule} is missing`);

const sources = (dir) =>
  readdirSync(join(root, dir), { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory()
      ? sources(join(dir, entry.name))
      : entry.name.endsWith(".sol")
        ? [readFileSync(join(root, dir, entry.name), "utf8")]
        : [],
  );
const code = sources("src")
  .join("\n")
  .replace(/\/\/.*$/gm, "");
const codeNames = new Set(code.match(/[A-Za-z_]\w*/g));
for (const file of readdirSync(join(root, "spec")).filter((name) => name.endsWith(".md"))) {
  // Formula blocks are not code.
  const text = spec(file).replace(/```[\s\S]*?```/g, "");
  for (const name of new Set(quoted(text)))
    if (!codeNames.has(name) && !otherNames.has(name)) fail(`${file}: ${name} is not in the code`);
}

if (problems.length > 0) {
  for (const problem of problems) console.error(problem);
  process.exit(1);
}
const total = (type, keep) =>
  Object.keys(contracts).reduce((sum, c) => sum + names(c, type, keep).size, 0);
console.log(
  `spec ok: ${total("function", changesState)} functions, ${allEvents.size} events, ` +
    `${total("error")} errors, ${guarded.size} rules`,
);
