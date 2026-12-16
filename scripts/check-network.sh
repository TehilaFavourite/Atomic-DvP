#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# First-start checks for the local QBFT network. Run after `docker compose up -d`.
#
# Usage: scripts/check-network.sh
#
# Checks, for the four validators:
#   - Foundry's EVM target is not newer than the fork active in genesis
#   - every node is healthy, reports the genesis chain ID, has 3 peers and has discovery off
#   - sync mode is FULL and the node key in the container is a 0400 file owned by besu
#     inside a tmpfs
#   - all nodes agree on the genesis block hash, and blocks are being produced
#   - the validator contract in genesis answers getValidators() with exactly the four node
#     addresses, Besu's own view (qbft_getValidatorsByBlockNumber) agrees, and the owner
#     is the temporary genesis owner or, after the handover, the timelock
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GENESIS="$ROOT/network/genesis.json"
COMPOSE=(docker compose -f "$ROOT/compose.yaml")
PORTS=(8545 8546 8547 8548)
FAILED=0

pass() { echo "ok    $*"; }
fail() {
  echo "FAIL  $*" >&2
  FAILED=1
}
check() {
  local what="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then pass "$what: $got"; else fail "$what: got '$got', want '$want'"; fi
}
rpc() {
  local port="$1" method="$2" params="${3:-[]}"
  curl -sS --max-time 5 -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" \
    "http://127.0.0.1:$port" | jq -c '.result'
}

# --- EVM target vs genesis fork ----------------------------------------------------------------
# Forks in order. The Foundry target must not come after the newest fork active at genesis,
# or contracts could use opcodes the chain does not have.
FORKS=(berlin london shanghai cancun prague osaka)
fork_rank() {
  local i
  for i in "${!FORKS[@]}"; do
    [[ "${FORKS[$i]}" == "$1" ]] && { echo "$i"; return; }
  done
  echo -1
}
GENESIS_FORK=""
for f in "${FORKS[@]}"; do
  if jq -e --arg b "${f}Block" --arg t "${f}Time" '.config | (.[$b] == 0) or (.[$t] == 0)' "$GENESIS" >/dev/null; then
    GENESIS_FORK="$f"
  fi
done
FOUNDRY_FORK="$(cd "$ROOT" && forge config --json | jq -r '.evm_version' | tr 'A-Z' 'a-z')"
if [[ "$(fork_rank "$FOUNDRY_FORK")" -lt 0 || -z "$GENESIS_FORK" ]]; then
  fail "EVM target: cannot rank foundry '$FOUNDRY_FORK' against genesis '$GENESIS_FORK'"
elif [[ "$(fork_rank "$FOUNDRY_FORK")" -le "$(fork_rank "$GENESIS_FORK")" ]]; then
  pass "EVM target: foundry '$FOUNDRY_FORK' is not newer than genesis fork '$GENESIS_FORK'"
else
  fail "EVM target: foundry '$FOUNDRY_FORK' is newer than genesis fork '$GENESIS_FORK'"
fi

# --- wait for the nodes to come up --------------------------------------------------------------
# Straight after `docker compose up -d` the containers are still "starting". Wait for all
# four health checks rather than failing a first run that was merely early.
for _ in $(seq 1 60); do
  HEALTH="$("${COMPOSE[@]}" ps --format json node1 node2 node3 node4 | jq -rs '[.[].Health] | unique | join(",")')"
  [[ "$HEALTH" == "healthy" ]] && break
  sleep 2
done

# --- per-node checks ---------------------------------------------------------------------------
CHAIN_ID="$(jq -r '.config.chainId' "$GENESIS")"
GENESIS_HASHES=()
for i in 0 1 2 3; do
  node="node$((i + 1))"
  port="${PORTS[$i]}"

  check "$node health" "$("${COMPOSE[@]}" ps --format json "$node" | jq -r '.Health')" "healthy"
  check "$node net_version" "$(rpc "$port" net_version | jq -r .)" "$CHAIN_ID"
  check "$node eth_chainId" "$(cast to-dec "$(rpc "$port" eth_chainId | jq -r .)")" "$CHAIN_ID"
  # Static peers are dialled with a retry interval, so allow up to 90s after start.
  peers=0
  for _ in $(seq 1 30); do
    peers="$(cast to-dec "$(rpc "$port" net_peerCount | jq -r .)")"
    [[ "$peers" == "3" ]] && break
    sleep 3
  done
  check "$node peer count" "$peers" "3"
  GENESIS_HASHES+=("$(rpc "$port" eth_getBlockByNumber '["0x0",false]' | jq -r '.hash')")

  env="$("${COMPOSE[@]}" exec -T "$node" env)"
  check "$node discovery" "$(grep '^BESU_DISCOVERY_ENABLED=' <<<"$env" | cut -d= -f2)" "false"
  check "$node sync mode" "$(grep '^BESU_SYNC_MODE=' <<<"$env" | cut -d= -f2)" "FULL"
  # No UDP discovery listener at all: Besu logs the discovery agent only when it starts one.
  # With discovery off Besu advertises discovery port 0 in its enode URL and opens no UDP
  # socket on the P2P port. (It still logs "Peer discovery mode: BOTH", which is only the
  # configured default.)
  # Captured first: with pipefail, `grep -q` exiting early would make the pipeline fail.
  logs="$("${COMPOSE[@]}" logs "$node" 2>&1)"
  if grep -q 'Enode URL enode://.*discport=0' <<<"$logs"; then
    pass "$node advertises discport=0"
  else
    fail "$node does not advertise discport=0"
  fi
  # /proc/net/udp lists local ports in hex; 30303 is 0x765F.
  udp="$("${COMPOSE[@]}" exec -T "$node" cat /proc/net/udp | awk '{print $2}')"
  if grep -qi ':765F$' <<<"$udp"; then
    fail "$node has a UDP listener on 30303"
  else
    pass "$node has no UDP listener on 30303"
  fi
  check "$node key file" \
    "$("${COMPOSE[@]}" exec -T "$node" stat -c '%a %U' /opt/besu/keys/key)" "400 besu"
  check "$node key dir is tmpfs" \
    "$("${COMPOSE[@]}" exec -T "$node" sh -c "grep ' /opt/besu/keys ' /proc/mounts | cut -d' ' -f3")" "tmpfs"
done
if [[ "$(printf '%s\n' "${GENESIS_HASHES[@]}" | sort -u | wc -l | tr -d ' ')" -eq 1 ]]; then
  pass "all nodes agree on genesis hash ${GENESIS_HASHES[0]}"
else
  fail "nodes disagree on the genesis hash: ${GENESIS_HASHES[*]}"
fi

# --- block production --------------------------------------------------------------------------
before="$(cast to-dec "$(rpc 8545 eth_blockNumber | jq -r .)")"
sleep 6
after="$(cast to-dec "$(rpc 8545 eth_blockNumber | jq -r .)")"
if [[ "$after" -gt "$before" ]]; then
  pass "blocks are being produced ($before -> $after in 6s)"
else
  fail "no new blocks in 6s (stuck at $before)"
fi

# --- validator contract ------------------------------------------------------------------------
CONTRACT="$(jq -r '.config.qbft.validatorcontractaddress' "$GENESIS")"
# The address files have no trailing newline, so print each on its own line.
WANT="$(for n in 1 2 3 4; do printf '%s\n' "$(<"$ROOT/network/nodes/node$n/address")"; done \
  | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
FROM_CONTRACT="$(cast call --rpc-url http://127.0.0.1:8545 "$CONTRACT" 'getValidators()(address[])' \
  | tr -d '[] ' | tr ',' '\n' | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
FROM_BESU="$(rpc 8545 qbft_getValidatorsByBlockNumber '["latest"]' | jq -r '.[]' | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
check "getValidators() matches the node addresses" "$FROM_CONTRACT" "$WANT"
check "Besu's validator set matches the node addresses" "$FROM_BESU" "$WANT"
# Before the handover the owner is the temporary genesis owner; afterwards it is the timelock
# recorded by scripts/deploy-governance.sh.
OWNER="$(cast call --rpc-url http://127.0.0.1:8545 "$CONTRACT" 'owner()(address)' | tr 'A-F' 'a-f')"
GENESIS_OWNER="$(tr 'A-F' 'a-f' <"$ROOT/network/keys/genesis-owner.address" | tr -d '[:space:]')"
TIMELOCK="$(jq -r '.timelock // empty' "$ROOT/deployments/local.json" 2>/dev/null | tr 'A-F' 'a-f' || true)"
if [[ "$OWNER" == "$GENESIS_OWNER" ]]; then
  pass "validator contract owner is the genesis owner (handover not done yet): $OWNER"
elif [[ -n "$TIMELOCK" && "$OWNER" == "$TIMELOCK" ]]; then
  pass "validator contract owner is the timelock: $OWNER"
else
  fail "validator contract owner $OWNER is neither the genesis owner nor the recorded timelock"
fi
check "validatorCount()" "$(cast call --rpc-url http://127.0.0.1:8545 "$CONTRACT" 'validatorCount()(uint256)')" "4"

if [[ "$FAILED" -ne 0 ]]; then
  echo "network checks FAILED" >&2
  exit 1
fi
echo "all network checks passed"
