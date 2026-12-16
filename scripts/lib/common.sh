# SPDX-License-Identifier: MIT
# Shared helpers for the network scripts. Source this file; do not run it.
#
# Reads per-network settings from network/config/<NETWORK>.json (default: local) and keeps
# deployed addresses in deployments/<NETWORK>.json.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NETWORK="${NETWORK:-local}"
CONFIG="$ROOT/network/config/$NETWORK.json"
DEPLOYMENTS="$ROOT/deployments/$NETWORK.json"
KEYS="$ROOT/network/keys"
ZERO_ADDRESS="0x0000000000000000000000000000000000000000"
ZERO_BYTES32="0x0000000000000000000000000000000000000000000000000000000000000000"

die() {
  echo "error: $*" >&2
  exit 1
}
step() { echo; echo "== $*"; }
ok() { echo "ok    $*"; }

[[ -f "$CONFIG" ]] || die "$CONFIG missing"
RPC_URL="$(jq -r '.rpcUrl' "$CONFIG")"
CHAIN_ID="$(jq -r '.chainId' "$CONFIG")"
VALIDATOR_SET="$(jq -r '.validatorSet' "$CONFIG")"
export ETH_RPC_URL="$RPC_URL"

lower() { tr 'A-F' 'a-f' <<<"$1"; }

# expect <what> <got> <want>: stop the script unless the two values are equal.
expect() {
  [[ "$2" == "$3" ]] || die "$1: got '$2', want '$3'"
  ok "$1: $2"
}

key_address() {
  local file="$KEYS/$1.address"
  [[ -f "$file" ]] || die "$file missing; run scripts/gen-governance-keys.sh"
  tr -d '[:space:]' <"$file"
}

# send_as <key name> <to> <signature> [args...]: send a transaction signed by a keystore key
# and fail unless it is mined successfully. The network has free gas, so the price is 0.
send_as() {
  local key="$1" receipt
  shift
  receipt="$(cast send --rpc-url "$RPC_URL" --keystore "$KEYS/$key" --password-file "$KEYS/.password" \
    --legacy --gas-price 0 --json "$@")" || die "transaction from $key failed: $*"
  [[ "$(jq -r '.status' <<<"$receipt")" == "0x1" ]] || die "transaction from $key reverted: $*"
  printf '%s' "$receipt"
}

# reverts <from> <to> <signature> [args...]: succeed only if simulating the call reverts.
# Prints the revert message.
reverts() {
  local from="$1" out
  shift
  if out="$(cast call --rpc-url "$RPC_URL" --from "$from" "$@" 2>&1)"; then
    return 1
  fi
  printf '%s' "$out" | tail -n 1
}

# Deployment record: set_deployment <jq path> <value>, get_deployment <jq path>.
set_deployment() {
  mkdir -p "$(dirname "$DEPLOYMENTS")"
  [[ -f "$DEPLOYMENTS" ]] || jq -n --arg n "$NETWORK" --argjson c "$CHAIN_ID" --arg r "$RPC_URL" \
    '{network: $n, chainId: $c, rpcUrl: $r}' >"$DEPLOYMENTS"
  local tmp
  tmp="$(mktemp)"
  jq --arg v "$2" "$1 = \$v" "$DEPLOYMENTS" >"$tmp" && cat "$tmp" >"$DEPLOYMENTS" && rm -f "$tmp"
}
get_deployment() {
  [[ -f "$DEPLOYMENTS" ]] || return 0
  jq -r "$1 // empty" "$DEPLOYMENTS"
}

wait_for_blocks() {
  local n="$1" start now
  start="$(cast block-number --rpc-url "$RPC_URL")"
  while :; do
    now="$(cast block-number --rpc-url "$RPC_URL")"
    [[ $((now - start)) -ge "$n" ]] && break
    sleep 1
  done
}

# wait_until_timestamp <unix time>: wait until the latest block's timestamp has reached it.
wait_until_timestamp() {
  local target="$1" ts
  while :; do
    ts="$(cast block --rpc-url "$RPC_URL" latest --field timestamp)"
    [[ "$ts" -ge "$target" ]] && break
    sleep 2
  done
}

# --- Safe ----------------------------------------------------------------------------------

# safe_signatures <safe> <to> <data> <key name>...: print the concatenated signatures of the
# given owners over the Safe's next transaction (value 0, a plain call, no refund).
# Safe requires signatures ordered by signer address, ascending.
safe_signatures() {
  local safe="$1" to="$2" data="$3" nonce hash sigs="" line
  shift 3
  nonce="$(cast call --rpc-url "$RPC_URL" "$safe" 'nonce()(uint256)')"
  hash="$(cast call --rpc-url "$RPC_URL" "$safe" \
    'getTransactionHash(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,uint256)(bytes32)' \
    "$to" 0 "$data" 0 0 0 0 "$ZERO_ADDRESS" "$ZERO_ADDRESS" "$nonce")"
  while read -r line; do
    local key="${line#* }" sig
    # --no-hash: sign the 32-byte Safe transaction hash itself, with no message prefix.
    sig="$(cast wallet sign --no-hash --keystore "$KEYS/$key" --password-file "$KEYS/.password" "$hash")"
    sigs+="${sig#0x}"
  done < <(for key in "$@"; do echo "$(lower "$(key_address "$key")") $key"; done | sort)
  printf '0x%s' "$sigs"
}

# safe_exec <safe> <to> <data> <key name>...: execute a Safe transaction signed by the given
# owners. Anyone can submit it; the deployer does here.
safe_exec() {
  local safe="$1" to="$2" data="$3" sigs
  sigs="$(safe_signatures "$@")"
  send_as deployer "$safe" \
    'execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)' \
    "$to" 0 "$data" 0 0 0 0 "$ZERO_ADDRESS" "$ZERO_ADDRESS" "$sigs" >/dev/null
}

# --- Timelock ------------------------------------------------------------------------------

# timelock_schedule <timelock> <safe> <target> <data> <predecessor> <salt> <key name>...
# Schedules one call through the Safe with the minimum delay and prints the operation id.
timelock_schedule() {
  local timelock="$1" safe="$2" target="$3" data="$4" predecessor="$5" salt="$6" delay call
  shift 6
  delay="$(cast call --rpc-url "$RPC_URL" "$timelock" 'getMinDelay()(uint256)' | awk '{print $1}')"
  call="$(cast calldata 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' \
    "$target" 0 "$data" "$predecessor" "$salt" "$delay")"
  safe_exec "$safe" "$timelock" "$call" "$@"
  cast call --rpc-url "$RPC_URL" "$timelock" 'hashOperation(address,uint256,bytes,bytes32,bytes32)(bytes32)' \
    "$target" 0 "$data" "$predecessor" "$salt"
}

# timelock_wait_ready <timelock> <operation id>: wait until the operation's delay has passed.
timelock_wait_ready() {
  local ready_at
  ready_at="$(cast call --rpc-url "$RPC_URL" "$1" 'getTimestamp(bytes32)(uint256)' "$2" | awk '{print $1}')"
  [[ "$ready_at" -gt 1 ]] || die "operation $2 is not scheduled"
  echo "      waiting for the timelock delay (ready at $ready_at)…"
  wait_until_timestamp "$ready_at"
}

# timelock_execute <timelock> <target> <data> <predecessor> <salt> [key name]
timelock_execute() {
  send_as "${6:-deployer}" "$1" 'execute(address,uint256,bytes,bytes32,bytes32)' "$2" 0 "$3" "$4" "$5" >/dev/null
}

# timelock_batch <timelock> <safe> <salt> <signer key 1> <signer key 2> -- <target> <data> [<target> <data>...]
# Schedules the calls as one batch through the Safe, waits out the delay and executes it.
# All calls run in one transaction: either every call succeeds or none is applied.
timelock_batch() {
  local timelock="$1" safe="$2" salt="$3" key1="$4" key2="$5" delay call id
  shift 6
  local targets=() values=() payloads=()
  while [[ $# -gt 0 ]]; do
    targets+=("$1")
    values+=("0")
    payloads+=("$2")
    shift 2
  done
  local t v p
  t="[$(IFS=,; echo "${targets[*]}")]"
  v="[$(IFS=,; echo "${values[*]}")]"
  p="[$(IFS=,; echo "${payloads[*]}")]"
  delay="$(cast call --rpc-url "$RPC_URL" "$timelock" 'getMinDelay()(uint256)' | awk '{print $1}')"
  call="$(cast calldata 'scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)' \
    "$t" "$v" "$p" "$ZERO_BYTES32" "$salt" "$delay")"
  safe_exec "$safe" "$timelock" "$call" "$key1" "$key2"
  id="$(cast call --rpc-url "$RPC_URL" "$timelock" \
    'hashOperationBatch(address[],uint256[],bytes[],bytes32,bytes32)(bytes32)' "$t" "$v" "$p" "$ZERO_BYTES32" "$salt")"
  ok "batch of ${#targets[@]} calls scheduled, operation $id"
  timelock_wait_ready "$timelock" "$id"
  send_as deployer "$timelock" 'executeBatch(address[],uint256[],bytes[],bytes32,bytes32)' \
    "$t" "$v" "$p" "$ZERO_BYTES32" "$salt" >/dev/null
  ok "batch executed"
}

# rolling_restart_nodes: restart the four validators one at a time, so the three others keep
# a quorum throughout. Each node must be healthy, have its three peers back and be importing
# new blocks before the next one is touched; two validators down at once would halt the chain.
rolling_restart_nodes() {
  local compose=(docker compose -f "$ROOT/compose.yaml") i=0 url node health peers head now
  for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
    i=$((i + 1))
    node="node$i"
    "${compose[@]}" restart "$node" >/dev/null 2>&1 || die "could not restart $node"
    health=""
    for _ in $(seq 1 60); do
      health="$("${compose[@]}" ps --format json "$node" | jq -r '.Health')"
      [[ "$health" == "healthy" ]] && break
      sleep 2
    done
    [[ "$health" == "healthy" ]] || die "$node did not become healthy after restart (health: $health)"
    peers=0
    for _ in $(seq 1 60); do
      peers="$(cast to-dec "$(cast rpc --rpc-url "$url" net_peerCount | tr -d '"')" 2>/dev/null || echo 0)"
      [[ "$peers" -ge 3 ]] && break
      sleep 2
    done
    [[ "$peers" -ge 3 ]] || die "$node has $peers peers after restart, want 3"
    head="$(cast block-number --rpc-url "$url")"
    now="$head"
    for _ in $(seq 1 60); do
      now="$(cast block-number --rpc-url "$url")"
      [[ "$now" -gt "$head" ]] && break
      sleep 2
    done
    [[ "$now" -gt "$head" ]] || die "$node is not importing blocks after restart (stuck at $head)"
    ok "$node restarted: healthy, $peers peers, block $now"
  done
}
