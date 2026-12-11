// Prints the environment variables of the indexer, the backend or the frontend from a deployment
// file, so no address is copied by hand. With --write it puts them in an env file instead,
// replacing earlier values of the same variables.
//
//   node tools/deployment-env.mjs indexer deployments/4663.json --write ../indexer/.env.local
//   node tools/deployment-env.mjs backend deployments/4663.json --write ../backend/.env
//   node tools/deployment-env.mjs frontend deployments/local/4663.json \
//     --rewards ../gedho-reward/deployments/local/4663.json --write ../frontend/.env.local

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

/**
 * Checks that the rewards were installed against the GedhoControl of the deployment: both files
 * name the chain, and rewards built for another GedhoControl (an older fork) must not be paired.
 */
export function checkRewards(deployment, rewards) {
  if (rewards.chainId !== deployment.chainId) {
    throw new Error(`rewards are on chain ${rewards.chainId}, the deployment on ${deployment.chainId}`);
  }
  if (rewards.control?.toLowerCase() !== deployment.control?.toLowerCase()) {
    throw new Error(`rewards were installed for GedhoControl ${rewards.control}, not ${deployment.control}`);
  }
}

/** The lines of one program, given the deployment and, if any, the rewards deployment. */
export function envLines(program, deployment, rewards) {
  if (rewards) checkRewards(deployment, rewards);
  switch (program) {
    case "indexer":
      return [
        `GEDHO_MARKETS_ADDRESS=${deployment.markets}`,
        `GEDHO_CONTROL_ADDRESS=${deployment.control}`,
        `GEDHO_START_BLOCK=${deployment.startBlock}`,
      ];
    case "backend":
      return [`GEDHO_CONTROL_ADDRESS=${deployment.control}`];
    case "frontend": {
      const value = rewards
        ? { ...deployment, rewards: { address: rewards.rewards, startBlock: rewards.startBlock } }
        : deployment;
      return [`NEXT_PUBLIC_GEDHO_DEPLOYMENT=${JSON.stringify(value)}`];
    }
    default:
      throw new Error(`unknown program ${program}: indexer, backend or frontend`);
  }
}

/** Name of the variable a line of an env file sets, or undefined for comments and blank lines. */
function nameOf(line) {
  const match = /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=/.exec(line);
  return match?.[1];
}

/**
 * `text` of an env file without its earlier lines of the variables in `lines`, and with `lines`
 * at its end. Only those lines are removed, one line each: a value written over several lines is
 * not supported (this tool writes every value on one line).
 */
export function replaceLines(text, lines) {
  const names = new Set(lines.map(nameOf));
  const kept = text.split(/\r\n|\r|\n/).filter((line) => !names.has(nameOf(line)));
  while (kept.length && kept[kept.length - 1].trim() === "") kept.pop();
  return `${[...kept, ...lines].join("\n")}\n`;
}

function main() {
  const [program, file, ...rest] = process.argv.slice(2);
  const options = {};
  for (let i = 0; i < rest.length; i += 2) {
    if (!["--rewards", "--write"].includes(rest[i]) || !rest[i + 1]) options.bad = true;
    else options[rest[i].slice(2)] = rest[i + 1];
  }
  if (!file || options.bad) {
    console.error(
      "Usage: node tools/deployment-env.mjs <indexer|backend|frontend> <deployment file> [--rewards <file>] [--write <env file>]",
    );
    process.exit(1);
  }
  const read = (path) => JSON.parse(readFileSync(path, "utf8"));
  const lines = envLines(program, read(file), options.rewards && read(options.rewards));
  if (!options.write) {
    console.log(lines.join("\n"));
    return;
  }
  const before = existsSync(options.write) ? readFileSync(options.write, "utf8") : "";
  writeFileSync(options.write, replaceLines(before, lines));
  console.log(`Wrote ${lines.length} variables to ${options.write}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
