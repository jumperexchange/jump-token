---
name: MigrateTokenAdmin
script: script/governance/MigrateTokenAdmin.s.sol
group: governance
type: reference
modes: [read]
read_only: true
writes_onchain: false
destructive: false
---

# MigrateTokenAdmin

Moves a CrossChainToken's admin authority from the Treasury Safe to the Governance Safe's timelock (0 delay) in two Safe transactions: 1. `begin` - Treasury Safe: beginDefaultAdminTransfer(govTimelock), grantRole(BURN_MINT_ADMIN_ROLE, govTimelock), setCCIPAdmin(govTimelock) 2. `accept` - Governance Safe, through the timelock (scheduleBatch + executeBatch in one Safe transaction): acceptDefaultAdminTransfer(), revokeRole(BURN_MINT_ADMIN_ROLE, treasury) Nothing here broadcasts. `begin` and `accept` check the live state, print the exact Safe transaction with its hashes for the signers to compare against their device, and write a Transaction Builder batch. `simulate` executes both Safe transactions on the fork through the real Safes (owner approvals pranked) and checks the end state. `accept` can be built before `begin` lands: it then executes `begin` on the local fork first.

## Inputs

| Env var | Description |
| --- | --- |
| `GOV_SAFE` | See the script header. |
| `GOV_TIMELOCK` | See the script header. |
| `GOV_TIMELOCK_SALT` | See the script header. |
| `SAFE_NONCE` | See the script header. |
| `TOKEN` | See the script header. |
| `TREASURY_SAFE` | See the script header. |

## Reference

- Script: [`script/governance/MigrateTokenAdmin.s.sol`](../../../script/governance/MigrateTokenAdmin.s.sol)
- Modes: read
- Read-only: true | Writes on-chain: false | Destructive: false

_This page is generated from the script by `script/docs/gen-primitives.mjs`. Edit the script's
`@notice` for the description, or `docs/primitives/_meta.json` for the authored context; do not edit
this file by hand._
