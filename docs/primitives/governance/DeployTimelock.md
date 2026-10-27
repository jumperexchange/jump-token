---
name: DeployTimelock
script: script/governance/DeployTimelock.s.sol
group: governance
type: reference
modes: [eoa]
read_only: false
writes_onchain: true
destructive: false
---

# DeployTimelock

Deploys a Safe-controlled OZ `TimelockController` through the deterministic CREATE2 factory: the Safe is the only proposer, canceller and executor, and the timelock has no external admin.

## Inputs

| Env var | Description |
| --- | --- |
| `TIMELOCK_DELAY` | See the script header. |
| `TIMELOCK_EXPECTED` | See the script header. |
| `TIMELOCK_SAFE` | See the script header. |
| `TIMELOCK_SALT` | See the script header. |
| `TOKEN_DEPLOYER` | See the script header. |

## Reference

- Script: [`script/governance/DeployTimelock.s.sol`](../../../script/governance/DeployTimelock.s.sol)
- Modes: eoa
- Read-only: false | Writes on-chain: true | Destructive: false

_This page is generated from the script by `script/docs/gen-primitives.mjs`. Edit the script's
`@notice` for the description, or `docs/primitives/_meta.json` for the authored context; do not edit
this file by hand._
