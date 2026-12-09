---
type: reference
---

# $JUMP: audit request

This document asks for a review of the $JUMP token deployment: its contracts as deployed, their
configuration on five chains, and the governance that controls them. It states the context, the
intended final state, and the places where the current state deliberately differs from it.

- Code: `lifinance/jump-token` at commit `78a041eeecb7084cbe026e1e35efcc9f37661adb`.
- On-chain state: read on 2026-12-04.

## 1. Context

$JUMP is deployed on Ethereum, Base, BNB Chain, Arbitrum One and Robinhood Chain.

### Token and supply

- The token is Chainlink's `CrossChainToken` 2.0.0 (`@chainlink/contracts-ccip` 2.0.0), deployed
  unmodified. JUMP has no Solidity of its own.
- Total supply is 1,000,000,000 JUMP (18 decimals), minted once on Ethereum to the Treasury Safe.
  On Ethereum `maxSupply` is 1,000,000,000 JUMP. On every other chain `maxSupply` is 0 (no cap) and
  nothing was pre-minted.
- Tokens move between chains over Chainlink CCIP as a Cross-Chain Token (CCT). Each chain has a
  `BurnMintTokenPool` 2.0.0 that burns on the source chain and mints on the destination chain. The
  pool is the only holder of the token's `MINTER_ROLE` and `BURNER_ROLE`.
- While all supply sits on Ethereum, a transfer into Ethereum reverts with `MaxSupplyExceeded`. This
  is expected and stops once supply has left Ethereum.
- The token has the same address on every chain because it was the token deployer's first
  transaction (nonce 0) on each chain. The timelocks are deployed with CREATE2 and also share one
  address. The pool shares one address on BNB Chain, Arbitrum and Robinhood Chain.

### Governance

Three Safe v1.5.0 multisigs, with the same addresses and the same three owners on every chain:

| Safe | Address | Purpose |
| --- | --- | --- |
| Treasury | `0x58A63F2F641c7563624Fa3aFc1Bf5cC427AD0937` | Holds the supply on Ethereum. No role on any contract. |
| Governance | `0xf9c14a3e10a5F31Ad21a64937c32a501C397247B` | Sole proposer, executor and canceller of the Gov timelock. |
| Admin | `0x4a57B034319F80bc378d4B4D74c9E8E3bD2BCaa8` | Sole proposer, executor and canceller of the Admin timelock. Rate limit admin on every pool. |

Two OpenZeppelin `TimelockController` instances, each administering itself:

| Timelock | Address | Controls |
| --- | --- | --- |
| Gov timelock | `0xD472d7Fa39fD67Aff3fd41946fFcE0566D9457a4` | Token: `DEFAULT_ADMIN_ROLE`, `BURN_MINT_ADMIN_ROLE`, `owner()`, CCIP admin. TokenAdminRegistry: JUMP's administrator. |
| Admin timelock | `0x4d8b261eB2dC1AB8A1b08488eA466CBA95A1dFeC` | Pool: `owner()` (lanes, remote pools, router, ownership). |

The Admin Safe sets rate limits on the pools directly, without the Admin timelock. Every other
privileged change goes Safe → timelock → contract.

Two deployer EOAs set the deployment up. Neither is meant to hold anything now:

| Deployer EOA | Address | Did |
| --- | --- | --- |
| Token deployer | `0x8E074360EBe367558EB5363eabE601eB396Ac450` | Deployed the tokens and pools, configured the lanes, and handed every role over. |
| Timelock deployer | `0xcf1A07FEd1b622B1d9B80D86DE06D8c43E4fBDdB` | Deployed the timelocks through the CREATE2 deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`. |

## 2. Scope

This is a review of deployed configuration. JUMP has no code of its own to review.

### Objective

1. Confirm that the on-chain state matches [section 3](#3-intended-final-state), apart from the
   items in [section 4](#4-current-exceptions).
2. Find any way to mint, burn, move, lock or block JUMP, or to change any in-scope configuration,
   other than through the governance described in [Governance](#governance).
3. Confirm that no address that deployed or configured any in-scope contract holds any power on any
   chain, including both deployer EOAs in [Governance](#governance) and whoever deployed the Safes:
   no role, ownership, admin right, pending transfer, Safe ownership or token balance that gives it
   control over JUMP or its configuration.

### In-scope contracts

On each of the five chains (35 contracts and 5 registry entries in total):

| Contract | Count per chain |
| --- | --- |
| JUMP token | 1 |
| JUMP `BurnMintTokenPool` | 1 |
| Gov timelock, Admin timelock | 2 |
| Treasury, Governance and Admin Safes | 3 |
| JUMP's entry in Chainlink's TokenAdminRegistry (the entry, not the registry contract) | 1 |

The addresses are in the [Addresses](#addresses) table below and in [Governance](#governance).

### In-scope areas

| Area | Covers |
| --- | --- |
| Access control | Every role, owner, admin and pending transfer on the token, pool, timelocks, Safes and registry entry. Who holds each one, and that nobody else does. |
| Supply | Every mint and burn path, `maxSupply` on each chain, and total supply across chains. |
| Cross-chain configuration | Each pool's router, supported chains, and remote token and remote pools for all 20 directed lanes. |
| Rate limits | Outbound and inbound buckets on both ends of every lane. |
| Governance | Timelock roles and delays. Safe owners, thresholds, modules and guards. |
| Consistency | The same configuration on every chain, apart from per-chain values (router, registry, pool address, `maxSupply`). |

### Known exceptions

The items in [section 4](#4-current-exceptions) are known. Report them only where the on-chain state
differs from how section 4 describes them, or where they create a risk section 4 does not state.

### Out of scope

- The source code of the third-party contracts as released: Chainlink CCIP
  (`@chainlink/contracts-ccip` 2.0.0, including `CrossChainToken` and `BurnMintTokenPool`),
  OpenZeppelin `TimelockController` 5.3.0 and Safe v1.5.0.
- Chainlink's CCIP infrastructure: routers, on-ramps, off-ramps, the TokenAdminRegistry contract
  itself, the risk management network and the oracle network.
- The scripts and tooling in this repository. The review covers the state they produced.
- Off-chain security: signer keys, signing devices, wallet software and RPC providers.
- Token economics and distribution.
- Chains not listed in the [Addresses](#addresses) table.

### Passes

| Pass | When | Covers |
| --- | --- | --- |
| 1 | Now | Everything above, against section 3 with the exceptions in section 4. |
| 2 | After [EXSC-1280](https://linear.app/lifi-linear/issue/EXSC-1280) and [EXSC-1407](https://linear.app/lifi-linear/issue/EXSC-1407) are done | The final timelock delays and Safe signers, and any other change since pass 1. This document is updated with the final values first. |

### Addresses

| Chain | Chain ID | CCIP selector | Token | Pool | TokenAdminRegistry |
| --- | --- | --- | --- | --- | --- |
| Ethereum | 1 | `5009297550715157269` | `0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0` | `0x4D60Ee0117963e58A8184431d4cD0d50Bcb28f90` | `0xb22764f98dD05c789929716D677382Df22C05Cb6` |
| Base | 8453 | `15971525489660198786` | `0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0` | `0xeeAea0abE934E6f660A5a0B91B4cd9e509842f12` | `0x6f6C373d09C07425BaAE72317863d7F6bb731e37` |
| BNB Chain | 56 | `11344663589394136015` | `0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0` | `0x6B65b23A7AD61F03DFE8286F7F9DDBbb42C78972` | `0x736Fd8660c443547a85e4Eaf70A49C1b7Bb008fc` |
| Arbitrum One | 42161 | `4949039107694359620` | `0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0` | `0x6B65b23A7AD61F03DFE8286F7F9DDBbb42C78972` | `0x39AE1032cF4B334a1Ed41cdD0833bdD7c7E7751E` |
| Robinhood Chain | 4663 | `6180753054346818345` | `0xb856D5E8404b3709F72F0D58AB0D9A9292c565A0` | `0x6B65b23A7AD61F03DFE8286F7F9DDBbb42C78972` | `0x1912C3cFafE8A76A32a92861d815aC2837F237Ca` |

The Safes and timelocks are at the addresses in [Governance](#governance) on every chain.

## 3. Intended final state

This is the state the deployment should be in once the exceptions in [section 4](#4-current-exceptions)
are closed, on every chain unless a row says otherwise.

### Token

| Property | Intended value |
| --- | --- |
| `DEFAULT_ADMIN_ROLE`, `defaultAdmin()` | Gov timelock, sole holder |
| `defaultAdminDelay()` | 0 |
| `BURN_MINT_ADMIN_ROLE` | Gov timelock, sole holder |
| `MINTER_ROLE`, `BURNER_ROLE` | That chain's pool, sole holder |
| `owner()`, `getCCIPAdmin()` | Gov timelock |
| `maxSupply()` | 1,000,000,000 JUMP on Ethereum, 0 elsewhere |
| Total supply across all chains | 1,000,000,000 JUMP |

### TokenAdminRegistry (JUMP entry)

| Property | Intended value |
| --- | --- |
| Administrator | Gov timelock |
| Pending administrator | none |
| Pool | That chain's pool |

### Pool

| Property | Intended value |
| --- | --- |
| `owner()` | Admin timelock |
| Rate limit admin | Admin Safe |
| Fee admin | none (`address(0)`) |
| Router | The CCIP Router for that chain |
| Supported chains | The four other chains |
| Remote token and remote pool per lane | The JUMP token and that chain's pool |

### Lanes

Every pool has a lane to each of the four other chains: 20 directed lanes in total. Every lane has
the same standard limits:

| Bucket | Capacity | Refill rate |
| --- | --- | --- |
| Outbound | 2,000,000 JUMP | 55.56 JUMP/s (2,000,000 per 10 hours) |
| Inbound | 2,200,000 JUMP | 61.11 JUMP/s |

The inbound bucket is 10% larger than the remote outbound bucket, so a transfer that passes the
source never fails at the destination for lack of capacity.

### Timelocks

| Property | Intended value |
| --- | --- |
| `PROPOSER_ROLE`, `EXECUTOR_ROLE`, `CANCELLER_ROLE` | That timelock's Safe, sole holder |
| `DEFAULT_ADMIN_ROLE` | The timelock itself, sole holder |
| `getMinDelay()` | Non-zero; final values set before pass 2 |

### Safes

| Property | Intended value |
| --- | --- |
| Owners and thresholds | Final list set before pass 2; identical on every chain |
| Modules, guard | none |

### Deployers

Both deployer EOAs, and any other address that deployed or configured an in-scope contract: no
role, ownership, admin right, pending transfer or Safe ownership on any chain.

## 4. Current exceptions

The current state matches [section 3](#3-intended-final-state) except for the items below. Each one
is deliberate and closed by the ticket named.

| Current state | Why | Closed by | After |
| --- | --- | --- | --- |
| Both timelocks have `getMinDelay()` 0 on every chain. | Lets the setup run in one Safe transaction per change while chains are still being added. | [EXSC-1280](https://linear.app/lifi-linear/issue/EXSC-1280) | Final delays, on every chain. |
| Safe owners and thresholds are interim: the same three owners everywhere; Treasury Safe 2 of 3 on Ethereum and Base, 3 of 3 on BNB Chain, Arbitrum and Robinhood Chain; Governance and Admin Safes 2 of 3. | The final signers are not set yet. | [EXSC-1407](https://linear.app/lifi-linear/issue/EXSC-1407) | Final owners and thresholds, identical on every chain. |
| The Ethereum → Arbitrum lane allows 220,000,000 JUMP: the Ethereum pool's outbound bucket for Arbitrum and the Arbitrum pool's inbound bucket for Ethereum both have a capacity of 220,000,000 JUMP. Refill rates are standard. | Temporary, for a one-off supply move from the Treasury Safe on Ethereum to Arbitrum in one CCIP message. | [EXSC-1406](https://linear.app/lifi-linear/issue/EXSC-1406) | Both buckets back to the standard limits. |

## 5. Records

- Script-sent transactions: `broadcast/` at the commit above, one directory per script and chain ID.
  The timelock deployments on Ethereum, Base and BNB Chain are not in `broadcast/`.
- Per-chain addresses and lane configuration: `project/<chain>.json`.
- Deploy and Safe execution records, with transaction hashes, in the pull request descriptions:

  | Pull request | Covers |
  | --- | --- |
  | [#3](https://github.com/lifinance/jump-token/pull/3) | Ethereum token deploy and role offer |
  | [#4](https://github.com/lifinance/jump-token/pull/4) | Base token deploy |
  | [#6](https://github.com/lifinance/jump-token/pull/6) | BNB Chain token deploy and handover to the Gov timelock. Two BNB Chain transaction hashes in its description are swapped. |
  | [#9](https://github.com/lifinance/jump-token/pull/9) | Ethereum, Base and BNB Chain pools and lanes |
  | [#14](https://github.com/lifinance/jump-token/pull/14) | Arbitrum deploy, activation, and Arbitrum lanes on the other chains |
  | [#15](https://github.com/lifinance/jump-token/pull/15) | Robinhood Chain deploy, activation, and Robinhood Chain lanes on the other chains |

- The raise of the Ethereum pool's outbound bucket for Arbitrum to 220,000,000 JUMP was executed by
  the Admin Safe on Ethereum at Safe nonce 3 (safeTxHash
  `0x4f348b9cb4435edf77e5d8c06e64c143efdcbf68c74df1d7d847cf4a796eee54`).
