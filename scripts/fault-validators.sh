#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# M6 fault scenario: stop one validator, then a second, then bring both back.
#
# Usage: scripts/fault-validators.sh
#
# With 4 QBFT validators the quorum is 3 (n = 3f + 1, f = 1):
#   1. Baseline: 4 validators, blocks advance, a transaction is mined.
#   2. Stop node4. 3 of 4 remain = quorum: blocks continue and a transaction is mined.
#      Blocks are slower whenever it is the stopped node's turn to propose, because the
#      others must wait for the round to time out.
#   3. Stop node3. 2 of 4 remain < quorum: the chain halts. No block is produced, and a
#      submitted transaction stays pending. Nothing is lost or forked: a halt is the safe
#      failure for a BFT chain.
#   4. Start node3. Quorum is back: the chain resumes without any manual step, and the
#      transaction that was pending during the halt is mined. Recovery is not instant:
#      round timeouts double with every failed round, so the nodes may wait out a long
#      round before agreeing again.
#   5. Start node4. All four validators are healthy, peered and on the same head.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

COMPOSE=(docker compose -f "$ROOT/compose.yaml")
NODE2_RPC="http://127.0.0.1:8546"
DEPLOYER="$(key_address deployer)"

block() { cast block-number --rpc-url "${1:-$RPC_URL}"; }

# blocks_in <seconds>: how many blocks node1 produced in that time.
blocks_in() {
  local b1 b2
  b1="$(block)"
  sleep "$1"
  b2="$(block)"
  echo $((b2 - b1))
}

# Restore the network however the script ends.
restore() {
  "${COMPOSE[@]}" start node3 node4 >/dev/null 2>&1 || true
}
trap restore EXIT

step "1. Baseline: four validators"
for n in 1 2 3 4; do
  expect "node$n health" "$("${COMPOSE[@]}" ps --format json "node$n" | jq -r '.Health')" "healthy"
done
PRODUCED="$(blocks_in 10)"
[[ "$PRODUCED" -ge 3 ]] || die "baseline: only $PRODUCED blocks in 10s"
ok "baseline: $PRODUCED blocks in 10s"
send_as deployer "$DEPLOYER" --value 0 >/dev/null
ok "baseline: a transaction was mined"

step "2. Stop one validator (node4): the chain must continue"
"${COMPOSE[@]}" stop node4 >/dev/null 2>&1
PRODUCED="$(blocks_in 30)"
[[ "$PRODUCED" -ge 3 ]] || die "with 3 of 4 validators only $PRODUCED blocks were produced in 30s"
ok "3 of 4 validators: $PRODUCED blocks in 30s (slower: node4's turns time out)"
send_as deployer "$DEPLOYER" --value 0 >/dev/null
ok "3 of 4 validators: a transaction was mined"
expect "Besu still lists 4 validators (a stopped validator is still a validator)" \
  "$(cast rpc qbft_getValidatorsByBlockNumber latest | jq 'length')" "4"

step "3. Stop a second validator (node3): the chain must halt"
"${COMPOSE[@]}" stop node3 >/dev/null 2>&1
sleep 10   # let any round already in flight finish
HALTED_AT="$(block)"
# Submit a transaction during the halt, without waiting for it.
PENDING_TX="$(cast send --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --legacy --gas-price 0 --async "$DEPLOYER" --value 0)"
sleep 30
expect "node1 block number after 30s with 2 of 4 validators" "$(block)" "$HALTED_AT"
expect "node2 block number" "$(block "$NODE2_RPC")" "$HALTED_AT"
if cast receipt --async --rpc-url "$RPC_URL" "$PENDING_TX" >/dev/null 2>&1; then
  die "a transaction was mined while the chain should be halted"
fi
ok "the transaction submitted during the halt is still pending"
ok "nodes 1 and 2 still answer RPC and agree on head $HALTED_AT: halted, not forked"

step "4. Restart node3: the chain must resume by itself"
"${COMPOSE[@]}" start node3 >/dev/null 2>&1
RESUMED=""
START="$(date +%s)"
for _ in $(seq 1 150); do
  if [[ "$(block)" -gt "$HALTED_AT" ]]; then
    RESUMED="$(( $(date +%s) - START ))"
    break
  fi
  sleep 2
done
[[ -n "$RESUMED" ]] || die "the chain did not resume within 300s of node3 returning"
ok "chain resumed ${RESUMED}s after node3 was restarted (block $(block))"
for _ in $(seq 1 30); do
  cast receipt --async --rpc-url "$RPC_URL" "$PENDING_TX" >/dev/null 2>&1 && break
  sleep 2
done
expect "the transaction submitted during the halt was mined after recovery" \
  "$(cast receipt --async --rpc-url "$RPC_URL" "$PENDING_TX" --json | jq -r '.status')" "0x1"

step "5. Restart node4: full recovery"
"${COMPOSE[@]}" start node4 >/dev/null 2>&1
trap - EXIT
for _ in $(seq 1 60); do
  [[ "$("${COMPOSE[@]}" ps --format json | jq -r '.Health' | sort -u)" == "healthy" ]] && break
  sleep 3
done
for n in 1 2 3 4; do
  expect "node$n health" "$("${COMPOSE[@]}" ps --format json "node$n" | jq -r '.Health')" "healthy"
done
# Every node must reach the same chain: compare the hash of one recent block on all four.
sleep 10
CHECK_AT="$(( $(block) - 2 ))"
HASHES="$(for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
  for _ in $(seq 1 30); do
    [[ "$(block "$url")" -ge "$CHECK_AT" ]] && break
    sleep 2
  done
  cast block --rpc-url "$url" "$CHECK_AT" --field hash
done | sort -u)"
[[ "$(wc -l <<<"$HASHES" | tr -d ' ')" -eq 1 ]] || die "nodes disagree on block $CHECK_AT: $HASHES"
ok "all four nodes have the same block $CHECK_AT ($HASHES)"
PRODUCED="$(blocks_in 10)"
[[ "$PRODUCED" -ge 3 ]] || die "after recovery only $PRODUCED blocks in 10s"
ok "after recovery: $PRODUCED blocks in 10s"

echo
echo "fault scenario passed"
