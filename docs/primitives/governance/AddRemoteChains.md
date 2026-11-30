---
name: AddRemoteChains
script: script/governance/AddRemoteChains.s.sol
group: governance
type: reference
modes: [read]
read_only: true
writes_onchain: false
destructive: false
---

# AddRemoteChains

Adds remote chains to a BurnMint pool owned by the Admin timelock: an Admin Safe batch that runs the pool's `applyChainUpdates` through the timelock.

## Inputs

| Env var | Description |
| --- | --- |
| `ADMIN_SAFE` | See the script header. |
| `ADMIN_SAFE_NONCE` | See the script header. |
| `ADMIN_TIMELOCK` | See the script header. |
| `ADMIN_TIMELOCK_SALT` | See the script header. |
| `OPERATION_ID` | See the script header. |
| `OPERATION_SALT` | See the script header. |
| `REMOTE_CHAINS` | See the script header. |
| `TOKEN` | See the script header. |
| `TOKEN_POOL` | See the script header. |

## Reference

- Script: [`script/governance/AddRemoteChains.s.sol`](../../../script/governance/AddRemoteChains.s.sol)
- Modes: read
- Read-only: true | Writes on-chain: false | Destructive: false

_This page is generated from the script by `script/docs/gen-primitives.mjs`. Edit the script's
`@notice` for the description, or `docs/primitives/_meta.json` for the authored context; do not edit
this file by hand._
