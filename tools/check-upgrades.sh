#!/usr/bin/env bash
# Checks storage and initializers of every upgradeable contract with the OpenZeppelin validator. Run after
# `forge build` on a clean `out/`. Contracts in `test/` are left out.
set -euo pipefail
npx --yes @openzeppelin/upgrades-core@1.48.0 validate out/build-info --exclude "test/**"
