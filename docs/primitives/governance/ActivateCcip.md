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

Puts a token's deployed and configured BurnMint pool into service under the governance timelocks (0 delay), in two Safe transactions per chain: `gov` - Governance Safe, through its timelock: grantMintAndBurnRoles(pool), registerAdminViaGetCCIPAdmin(token), acceptAdminRole(token), setPool(token, pool) `admin` - Admin Safe, through its timelock: pool.acceptOwnership() Before either, the pool deployer configures the pool's lanes and rate limits, sets rateLimitAdmin to the Admin Safe and calls transferOwnership(ADMIN_TIMELOCK).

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
