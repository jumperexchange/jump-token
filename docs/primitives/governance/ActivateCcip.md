---
name: ActivateCcip
script: script/governance/ActivateCcip.s.sol
group: governance
type: reference
modes: [read]
read_only: true
writes_onchain: false
destructive: false
---

# ActivateCcip

Puts a configured BurnMint pool into service in two Safe batches per chain: `admin` accepts pool ownership via the Admin timelock, then `gov` grants mint/burn and registers the pool via the Governance timelock.

## Inputs

| Env var | Description |
| --- | --- |
| `ADMIN_SAFE` | See the script header. |
| `ADMIN_SAFE_NONCE` | See the script header. |
| `ADMIN_TIMELOCK` | See the script header. |
| `ADMIN_TIMELOCK_SALT` | See the script header. |
| `GOV_SAFE` | See the script header. |
| `GOV_SAFE_NONCE` | See the script header. |
| `GOV_TIMELOCK` | See the script header. |
| `GOV_TIMELOCK_SALT` | See the script header. |
| `TOKEN` | See the script header. |
| `TOKEN_DEPLOYER` | See the script header. |
| `TOKEN_POOL` | See the script header. |

## Reference

- Script: [`script/governance/ActivateCcip.s.sol`](../../../script/governance/ActivateCcip.s.sol)
- Modes: read
- Read-only: true | Writes on-chain: false | Destructive: false

_This page is generated from the script by `script/docs/gen-primitives.mjs`. Edit the script's
`@notice` for the description, or `docs/primitives/_meta.json` for the authored context; do not edit
this file by hand._
