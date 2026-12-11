// Tests of the Node tools: node --test tools/

import assert from "node:assert/strict";
import { test } from "node:test";

import { render } from "./contracts-ts.mjs";
import { envLines, replaceLines } from "./deployment-env.mjs";
import { nextDeployment } from "./deployment.mjs";
import { joinAbis } from "./export-abi.mjs";

const a = (n) => `0x${n.toString(16).padStart(40, "0")}`;
const set = (n) => `(${[1, 2, 3, 4, 5, 6, 7].map((i) => a(n * 10 + i)).join(", ")})`;
const ret = (value, type = "address") => ({ internal_type: type, value });

function run({
  control = a(1),
  markets = a(2),
  label = "ETH",
  setBase = 1,
  created = true,
  status = "0x1",
  registered = "true",
  fork = false,
} = {}) {
  const l1 = fork ? {} : { l1BlockNumber: "0x1" };
  return {
    chain: 4663,
    returns: {
      control: ret(control),
      markets: ret(markets),
      timelock24: ret(a(3)),
      timelock72: ret(a(4)),
      timelock7d: ret(a(5)),
      label: ret(label, "string"),
      set: ret(set(setBase), "struct IGedhoMarkets.Set"),
      registered: ret(registered, "bool"),
    },
    transactions: [{}, {}],
    pending: [],
    receipts: [
      { status, blockNumber: "0x10", contractAddress: a(99), ...l1 },
      { status: "0x1", blockNumber: "0x11", contractAddress: created ? control : a(98), ...l1 },
    ],
  };
}

test("a new GedhoControl starts the file at its block", () => {
  const d = nextDeployment(run(), undefined);
  assert.equal(d.startBlock, 17);
  assert.equal(d.control, a(1));
  assert.deepEqual(d.sets, [
    {
      label: "ETH",
      market: a(11),
      vault: a(12),
      queue: a(13),
      series: a(14),
      oracle: a(15),
      codec: a(16),
      zap: a(17),
      registered: true,
    },
  ]);
});

test("a market the signer could not register is marked so", () => {
  assert.equal(nextDeployment(run({ registered: "false" }), undefined).sets[0].registered, false);
});

test("an unfinished run is refused, whatever it returned", () => {
  const unmined = { ...run(), receipts: [] };
  assert.throws(() => nextDeployment(unmined, undefined), /not complete: 0 of 2/);
  const waiting = { ...run(), pending: ["0xabc"] };
  assert.throws(() => nextDeployment(waiting, undefined), /not complete/);
});

test("receipts of a local fork need --local", () => {
  assert.throws(() => nextDeployment(run({ fork: true }), undefined), /--local/);
  assert.equal(nextDeployment(run({ fork: true }), undefined, { local: true }).startBlock, 17);
});

test("a market on the existing GedhoControl is added and the start block kept", () => {
  const first = nextDeployment(run(), undefined);
  const d = nextDeployment(run({ label: "BTC", setBase: 2, created: false }), first);
  assert.equal(d.startBlock, 17);
  assert.deepEqual(
    d.sets.map((s) => [s.label, s.vault]),
    [
      ["ETH", a(12)],
      ["BTC", a(22)],
    ],
  );
});

test("a label installed again replaces its market in place", () => {
  const first = nextDeployment(run(), undefined);
  const two = nextDeployment(run({ label: "BTC", setBase: 2, created: false }), first);
  const again = nextDeployment(run({ setBase: 3, created: false }), two);
  assert.deepEqual(
    again.sets.map((s) => [s.label, s.vault]),
    [
      ["ETH", a(32)],
      ["BTC", a(22)],
    ],
  );
});

test("a run with another GedhoMarkets on the same GedhoControl is refused", () => {
  const first = nextDeployment(run(), undefined);
  assert.throws(
    () => nextDeployment(run({ markets: a(9), label: "BTC", created: false }), first),
    /GedhoMarkets/,
  );
});

test("a run on a GedhoControl the file does not hold is refused", () => {
  assert.throws(() => nextDeployment(run({ created: false }), undefined), /does not hold/);
  const other = nextDeployment(run({ control: a(7) }), undefined);
  assert.throws(() => nextDeployment(run({ created: false }), other), /does not hold/);
});

test("a run with a failed transaction is refused", () => {
  assert.throws(() => nextDeployment(run({ status: "0x0" }), undefined), /failed/);
});

test("env lines of each program", () => {
  const d = nextDeployment(run(), undefined);
  assert.deepEqual(envLines("indexer", d), [
    `GEDHO_MARKETS_ADDRESS=${a(2)}`,
    `GEDHO_CONTROL_ADDRESS=${a(1)}`,
    "GEDHO_START_BLOCK=17",
  ]);
  assert.deepEqual(envLines("backend", d), [`GEDHO_CONTROL_ADDRESS=${a(1)}`]);
  const rewards = { chainId: 4663, control: a(1), rewards: a(50), startBlock: 20 };
  const [line] = envLines("frontend", d, rewards);
  const value = JSON.parse(line.slice("NEXT_PUBLIC_GEDHO_DEPLOYMENT=".length));
  assert.deepEqual(value.rewards, { address: a(50), startBlock: 20 });
  assert.throws(() => envLines("frontend", d, { ...rewards, chainId: 1 }), /chain/);
  assert.throws(() => envLines("frontend", d, { ...rewards, control: a(7) }), /GedhoControl/);
});

test("--write replaces earlier values and keeps the rest", () => {
  const before = "RPC_URL=x\nGEDHO_START_BLOCK=1\n# note\nGEDHO_CONTROL_ADDRESS=old\n";
  assert.equal(
    replaceLines(before, ["GEDHO_CONTROL_ADDRESS=new", "GEDHO_START_BLOCK=2"]),
    "RPC_URL=x\n# note\nGEDHO_CONTROL_ADDRESS=new\nGEDHO_START_BLOCK=2\n",
  );
  assert.equal(replaceLines("", ["A=1"]), "A=1\n");
});

test("--write handles export, spaces, CRLF, comments and lines without =", () => {
  const before = [
    "export GEDHO_CONTROL_ADDRESS=old",
    'GEDHO_START_BLOCK = "1" # note',
    "GEDHO_CONTROL_ADDRESSX",
    "# GEDHO_START_BLOCK=5",
    'NEXT_PUBLIC_GEDHO_DEPLOYMENT="',
    "KEEP=1",
    "",
  ].join("\r\n");
  assert.equal(
    replaceLines(before, [
      "GEDHO_CONTROL_ADDRESS=new",
      "GEDHO_START_BLOCK=2",
      "NEXT_PUBLIC_GEDHO_DEPLOYMENT={}",
    ]),
    [
      "GEDHO_CONTROL_ADDRESSX",
      "# GEDHO_START_BLOCK=5",
      "KEEP=1",
      "GEDHO_CONTROL_ADDRESS=new",
      "GEDHO_START_BLOCK=2",
      "NEXT_PUBLIC_GEDHO_DEPLOYMENT={}",
      "",
    ].join("\n"),
  );
  assert.equal(replaceLines("GEDHO_START_BLOCK=1\rKEEP=1\r", ["GEDHO_START_BLOCK=2"]), "KEEP=1\nGEDHO_START_BLOCK=2\n");
  // A value of another variable over several lines is left alone.
  assert.equal(replaceLines('OTHER="a\nb"\n', ["GEDHO_START_BLOCK=2"]), 'OTHER="a\nb"\nGEDHO_START_BLOCK=2\n');
  assert.equal(replaceLines("\n", ["A=1"]), "A=1\n");
});

test("the deployments of the frontend pair rewards with their GedhoControl only", () => {
  const d = { chainId: 4663, control: a(1), sets: [] };
  const r = { chainId: 4663, control: a(1), rewards: a(50), startBlock: 20 };
  const table = (deployments, rewardsDeployments) =>
    render({ abis: {}, deployments, rewardsDeployments })["deployments.ts"];
  assert.match(table({ 4663: d }, { 4663: r }), /"address": "0x0+32"/);
  assert.throws(() => table({ 4663: d }, { 4663: { ...r, control: a(7) } }), /GedhoControl/);
  assert.throws(() => table({ 1: d }, {}), /is of chain 4663/);
  assert.throws(() => table({}, { 4663: r }), /no install of the contracts/);
});

test("joined ABIs keep one copy of an item and refuse a different shape", () => {
  const f = (outputs, mutability = "view") => ({
    type: "function",
    name: "f",
    inputs: [],
    outputs,
    stateMutability: mutability,
  });
  const named = f([{ name: "x", type: "uint256" }]);
  const joined = joinAbis([[named], [f([{ name: "", type: "uint256" }])]]);
  assert.deepEqual(joined, [named]);
  assert.throws(() => joinAbis([[named], [f([{ name: "x", type: "int256" }])]]), /differs/);
  assert.throws(() => joinAbis([[named], [f([{ name: "x", type: "uint256" }], "nonpayable")]]), /differs/);
});
