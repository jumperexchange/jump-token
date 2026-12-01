#!/usr/bin/env bash
# add-remote-chain.sh <local> <remote>: the Admin Safe batch that adds the <remote> lane to the JUMP
# pool on <local>, which the Admin timelock owns. The batch has two calls to the timelock, schedule and
# execute (the delay is 0), wrapping the pool's applyChainUpdates.
#
# Inputs come from the repo's stores, nothing is typed in:
#   project/<local>.json   addresses.active.tokenPool and lanes.<remote> (make add-lane, both buckets)
#   project/<remote>.json  addresses.active.token and .tokenPool
#   config/chains/*.json   the selector and the RPC env var name (resolved through .env)
#   jump/governance.env    ADMIN_SAFE and ADMIN_TIMELOCK
#
# It runs the batch from the Admin Safe on an anvil fork and checks the new lane before writing
# batches/jump-add-<remote>.<chainId>.json for the Safe Transaction Builder. It sends nothing on chain.
# SALT (optional, default 0x0) changes the timelock operation id, only needed to repeat a batch.
#
#   bash jump/add-remote-chain.sh ethereum-mainnet ethereum-mainnet-arbitrum-1
set -euo pipefail
cd "$(dirname "$0")/.."

die() {
    echo "add-remote-chain: $*" >&2
    exit 1
}

[ $# -eq 2 ] || die "usage: bash jump/add-remote-chain.sh <local> <remote>"
local_chain="$1"
remote_chain="$2"
zero32=0x0000000000000000000000000000000000000000000000000000000000000000
salt="${SALT:-$zero32}"

gov() { sed -n "s/^$1=//p" jump/governance.env; }
admin_safe="$(gov ADMIN_SAFE)"
timelock="$(gov ADMIN_TIMELOCK)"
token="$(gov TOKEN)"
[ -n "$admin_safe" ] && [ -n "$timelock" ] && [ -n "$token" ] ||
    die "jump/governance.env lacks ADMIN_SAFE, ADMIN_TIMELOCK or TOKEN"

for f in "config/chains/$local_chain.json" "config/chains/$remote_chain.json" \
    "project/$local_chain.json" "project/$remote_chain.json"; do
    [ -f "$f" ] || die "$f does not exist"
done
local_store="project/$local_chain.json"
remote_store="project/$remote_chain.json"

# ---- lane and addresses from the stores
lane="$(jq -c --arg r "$remote_chain" '.lanes[$r] // empty' "$local_store")"
[ -n "$lane" ] || die "$local_store has no lanes.$remote_chain; declare it with make add-lane first"
selector="$(jq -r '.remoteSelector' <<<"$lane")"
[ "$selector" = "$(jq -r '.chainSelector' "config/chains/$remote_chain.json")" ] ||
    die "lanes.$remote_chain.remoteSelector $selector is not config/chains/$remote_chain.json's chainSelector"
[ "$(jq -r '.chainFamily // "evm"' "config/chains/$remote_chain.json")" = evm ] ||
    die "$remote_chain is not an EVM chain"

out_cap="$(jq -r '.capacity // "0"' <<<"$lane")"
out_rate="$(jq -r '.rate // "0"' <<<"$lane")"
in_cap="$(jq -r '.inbound.capacity // "0"' <<<"$lane")"
in_rate="$(jq -r '.inbound.rate // "0"' <<<"$lane")"
for v in "$out_cap" "$out_rate" "$in_cap" "$in_rate"; do
    [ "$v" != 0 ] || die "lanes.$remote_chain must declare a non-zero outbound and inbound capacity and rate"
done
[ "$(jq 'has("v2")' <<<"$lane")" = false ] ||
    die "lanes.$remote_chain has a v2{} block (fast finality, fees or CCVs); this batch does not apply it"

is_address() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]]; }
pool="$(jq -r '.addresses.active.tokenPool // ""' "$local_store")"
remote_pool="$(jq -r '.addresses.active.tokenPool // ""' "$remote_store")"
remote_token="$(jq -r '.addresses.active.token // ""' "$remote_store")"
is_address "$pool" || die "$local_store has no addresses.active.tokenPool"
is_address "$remote_pool" || die "$remote_store has no EVM addresses.active.tokenPool"
is_address "$remote_token" || die "$remote_store has no EVM addresses.active.token"
same() { [ "$(tr '[:upper:]' '[:lower:]' <<<"$1")" = "$(tr '[:upper:]' '[:lower:]' <<<"$2")" ]; }
same "$remote_token" "$token" || die "$remote_store token $remote_token is not JUMP's TOKEN $token"

rpc_env="$(jq -r '.rpcEnv' "config/chains/$local_chain.json")"
rpc="$(bash script/config/dotenv-get.sh "$rpc_env")"
[ -n "$rpc" ] || die "$rpc_env is not set (environment or .env)"
chain_id="$(jq -r '.chainId' "config/chains/$local_chain.json")"

# Every chain read is assigned before it is compared: `x="$(read_chain ...)"` stops the run on an RPC
# error (set -e), where a failed call inside a comparison would read as "" and blame the wrong check.
read_chain() {
    local out
    out="$(cast call "$@")" || die "reading $2 on $1 failed (RPC error or rate limit?)"
    [ -n "$out" ] || die "reading $2 on $1 returned nothing"
    printf '%s\n' "$out"
}
rpc_chain="$(cast chain-id --rpc-url "$rpc")" || die "$rpc_env did not answer"
[ "$rpc_chain" = "$chain_id" ] || die "$rpc_env is chain $rpc_chain, not $chain_id"

# ---- on-chain preconditions
version="$(read_chain "$pool" 'typeAndVersion()(string)' --rpc-url "$rpc")"
[ "$version" = '"BurnMintTokenPool 2.0.0"' ] || die "$pool is $version, not a BurnMintTokenPool 2.0.0"
pool_token="$(read_chain "$pool" 'getToken()(address)' --rpc-url "$rpc")"
same "$pool_token" "$token" || die "pool $pool is the pool of $pool_token, not JUMP's TOKEN $token"
owner="$(read_chain "$pool" 'owner()(address)' --rpc-url "$rpc")"
same "$owner" "$timelock" || die "pool $pool is owned by $owner, not ADMIN_TIMELOCK $timelock"
delay="$(read_chain "$timelock" 'getMinDelay()(uint256)' --rpc-url "$rpc")"
[ "$delay" = 0 ] ||
    die "the Admin timelock delay is $delay, not 0; schedule and execute must be separate Safe transactions"
supported="$(read_chain "$pool" 'isSupportedChain(uint64)(bool)' "$selector" --rpc-url "$rpc")"
[ "$supported" = false ] || die "the pool already has a lane to $remote_chain; this only adds lanes"

# ---- calldata
enc_pool="$(cast abi-encode 'f(address)' "$remote_pool")"
enc_token="$(cast abi-encode 'f(address)' "$remote_token")"
update="$(cast calldata \
    'applyChainUpdates(uint64[],(uint64,bytes[],bytes,(bool,uint128,uint128),(bool,uint128,uint128))[])' \
    '[]' "[($selector,[$enc_pool],$enc_token,(true,$out_cap,$out_rate),(true,$in_cap,$in_rate))]")"
schedule="$(cast calldata 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' \
    "$pool" 0 "$update" "$zero32" "$salt" 0)"
execute="$(cast calldata 'execute(address,uint256,bytes,bytes32,bytes32)' "$pool" 0 "$update" "$zero32" "$salt")"
operation="$(read_chain "$timelock" 'hashOperation(address,uint256,bytes,bytes32,bytes32)(bytes32)' \
    "$pool" 0 "$update" "$zero32" "$salt" --rpc-url "$rpc")"
exists="$(read_chain "$timelock" 'isOperation(bytes32)(bool)' "$operation" --rpc-url "$rpc")"
[ "$exists" = false ] || die "timelock operation $operation already exists; set SALT to send the same batch again"

# ---- dry run on an anvil fork, as the Admin Safe
port=$((20000 + RANDOM % 20000))
fork="http://127.0.0.1:$port"
# The dev accounts' balance marks this run's anvil, so another run's node on the same port is refused.
marker_eth=$((1000 + RANDOM))
anvil --fork-url "$rpc" --port "$port" --balance "$marker_eth" --retries 10 --fork-retry-backoff 2000 --silent &
anvil_pid=$!
trap 'kill "$anvil_pid" 2>/dev/null || true' EXIT
for _ in $(seq 1 120); do
    kill -0 "$anvil_pid" 2>/dev/null || die "anvil exited before serving the fork (port $port busy, or the RPC refused)"
    cast chain-id --rpc-url "$fork" >/dev/null 2>&1 && break
    sleep 0.5
done
fork_chain="$(cast chain-id --rpc-url "$fork")" || die "anvil did not answer on port $port within 60s"
[ "$fork_chain" = "$chain_id" ] || die "port $port serves chain $fork_chain, not a fork of $chain_id"
dev_balance="$(cast balance 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --rpc-url "$fork")"
[ "$dev_balance" = "$(cast to-wei "$marker_eth")" ] ||
    die "port $port is served by another anvil (a concurrent run?); rerun"
cast rpc anvil_impersonateAccount "$admin_safe" --rpc-url "$fork" >/dev/null
cast rpc anvil_setBalance "$admin_safe" 0xDE0B6B3A7640000 --rpc-url "$fork" >/dev/null
for data in "$schedule" "$execute"; do
    cast send --unlocked --from "$admin_safe" "$timelock" "$data" --rpc-url "$fork" >/dev/null ||
        die "the batch failed on the fork (a revert, or an RPC error such as a rate limit; see above)"
done

added="$(read_chain "$pool" 'isSupportedChain(uint64)(bool)' "$selector" --rpc-url "$fork")"
[ "$added" = true ] || die "fork: the lane was not added"
pools="$(read_chain "$pool" 'getRemotePools(uint64)(bytes[])' "$selector" --rpc-url "$fork")"
same "$pools" "[$enc_pool]" || die "fork: the remote pools are $pools, not [$remote_pool]"
lane_token="$(read_chain "$pool" 'getRemoteToken(uint64)(bytes)' "$selector" --rpc-url "$fork")"
same "$lane_token" "$enc_token" || die "fork: the remote token is $lane_token, not $remote_token"
# Two TokenBuckets (tokens, lastUpdated, isEnabled, capacity, rate), outbound first.
state="$(read_chain "$pool" 'getCurrentRateLimiterState(uint64,bool)' "$selector" false --rpc-url "$fork")"
[ ${#state} -eq 642 ] || die "fork: getCurrentRateLimiterState returned ${#state} chars, not two buckets"
word() { cast to-dec "0x${state:$((2 + 64 * $1)):64}"; }
outbound="$(word 2) $(word 3) $(word 4)"
inbound="$(word 7) $(word 8) $(word 9)"
[ "$outbound" = "1 $out_cap $out_rate" ] || die "fork: the outbound limit is wrong (enabled capacity rate: $outbound)"
[ "$inbound" = "1 $in_cap $in_rate" ] || die "fork: the inbound limit is wrong (enabled capacity rate: $inbound)"

# ---- Safe Transaction Builder batch
mkdir -p batches
out="batches/jump-add-$remote_chain.$chain_id.json"
jq -n --arg chainId "$chain_id" --arg safe "$admin_safe" --arg to "$timelock" \
    --arg name "jump-add-$remote_chain" --arg schedule "$schedule" --arg execute "$execute" \
    --arg description "Add the $remote_chain lane to the JUMP pool $pool through the Admin timelock" \
    '{version: "1.0", chainId: $chainId, createdAt: 0,
	  meta: {name: $name, description: $description, txBuilderVersion: "1.17.1",
	         createdFromSafeAddress: $safe, createdFromOwnerAddress: ""},
	  transactions: [$schedule, $execute] | map({to: $to, value: "0", data: ., contractMethod: null,
	                                           contractInputsValues: null})}' >"$out"

echo "Lane $local_chain -> $remote_chain ($selector)"
echo "  pool $pool, remote pool $remote_pool, remote token $remote_token"
echo "  outbound $out_cap @ $out_rate/s, inbound $in_cap @ $in_rate/s"
echo "Fork dry run OK: the Admin Safe's schedule + execute added the lane as declared."
echo "Timelock operation: $operation"
echo "NOT SENT (Safe batch to sign): $out, for Admin Safe $admin_safe on chain $chain_id"
