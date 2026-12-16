#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Integration run: add a fifth validator through governance, then remove it.
#
# Usage: scripts/integration-validator5.sh
#
# Requires the network to be running and scripts/deploy-governance.sh to have completed.
#
#   1. Start node5 and wait until it is fully synced with the four validators.
#   2. Safe (2 of 3) schedules addValidator(node5) on the timelock; wait out the delay.
#   3. Check node5 is still synced, then execute. From the next block node5 counts
#      towards the quorum, so it must already be online: with 5 validators the quorum is 4,
#      and a fifth validator that is down uses up the network's whole fault tolerance.
#   4. Verify the contract and Besu both report 5 validators, blocks continue, and node5
#      proposes a block.
#   5. Schedule, wait and execute removeValidator(node5); verify 4 validators and that
#      blocks continue. Stop node5.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

COMPOSE=(docker compose -f "$ROOT/compose.yaml" --profile node5)
NODE5_RPC="http://127.0.0.1:8549"
TIMELOCK="$(get_deployment '.timelock')"
SAFE="$(get_deployment '.safe.governanceSafe')"
[[ -n "$TIMELOCK" && -n "$SAFE" ]] || die "governance is not deployed; run scripts/deploy-governance.sh"

validators_from_contract() {
  cast call "$VALIDATOR_SET" 'getValidators()(address[])' | tr -d '[] ' | tr ',' '\n' | tr 'A-F' 'a-f' | sort | tr '\n' ' '
}
validators_from_besu() {
  cast rpc qbft_getValidatorsByBlockNumber latest | jq -r '.[]' | tr 'A-F' 'a-f' | sort | tr '\n' ' '
}
expect_blocks_advance() {
  local b1 b2
  b1="$(cast block-number)"
  sleep 8
  b2="$(cast block-number)"
  [[ "$b2" -gt "$b1" ]] || die "$1: chain stuck at block $b1"
  ok "$1: blocks continue ($b1 -> $b2)"
}
# Synced = connected to all four validators, not syncing, and within one block of node1.
node5_is_synced() {
  local peers syncing head5 head1
  peers="$(cast to-dec "$(cast rpc --rpc-url "$NODE5_RPC" net_peerCount 2>/dev/null | tr -d '"')" 2>/dev/null)" || return 1
  syncing="$(cast rpc --rpc-url "$NODE5_RPC" eth_syncing 2>/dev/null)" || return 1
  head5="$(cast block-number --rpc-url "$NODE5_RPC" 2>/dev/null)" || return 1
  head1="$(cast block-number)"
  [[ "$peers" -eq 4 && "$syncing" == "false" && $((head1 - head5)) -le 1 && "$head5" -gt 0 ]]
}
require_node5_synced() {
  for _ in $(seq 1 60); do
    if node5_is_synced; then
      ok "$1: node5 is synced (block $(cast block-number --rpc-url "$NODE5_RPC"), 4 peers)"
      return
    fi
    sleep 3
  done
  die "$1: node5 is not synced"
}

step "Preflight"
expect "validator set owner is the timelock" "$(cast call "$VALIDATOR_SET" 'owner()(address)')" "$TIMELOCK"
expect "validator count" "$(cast call "$VALIDATOR_SET" 'validatorCount()(uint256)')" "4"

step "Start node5 and wait for it to sync"
[[ -f "$ROOT/network/nodes/node5/key" ]] || "$ROOT/scripts/gen-node-keys.sh" 5
NODE5="$(tr -d '[:space:]' <"$ROOT/network/nodes/node5/address")"
"${COMPOSE[@]}" up -d node5 >/dev/null 2>&1
require_node5_synced "before scheduling"
expect "node5 is not yet a validator" "$(cast call "$VALIDATOR_SET" 'isValidator(address)(bool)' "$NODE5")" "false"

# A fresh salt per run: an executed operation id can never be scheduled again.
RUN_ID="$(date +%s)"

step "Add node5: Safe schedules, delay, execute"
ADD="$(cast calldata 'addValidator(address)' "$NODE5")"
SALT="$(cast keccak "add-node5-$RUN_ID")"
OPERATION="$(timelock_schedule "$TIMELOCK" "$SAFE" "$VALIDATOR_SET" "$ADD" "$ZERO_BYTES32" "$SALT" safe-owner-2 safe-owner-3)"
ok "scheduled, operation $OPERATION"
timelock_wait_ready "$TIMELOCK" "$OPERATION"
require_node5_synced "immediately before execution"
timelock_execute "$TIMELOCK" "$VALIDATOR_SET" "$ADD" "$ZERO_BYTES32" "$SALT"
ADDED_AT="$(cast block-number)"
ok "executed at or before block $ADDED_AT"

WANT5="$(for n in 1 2 3 4 5; do printf '%s\n' "$(<"$ROOT/network/nodes/node$n/address")"; done | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
wait_for_blocks 2
expect "contract reports 5 validators" "$(validators_from_contract)" "$WANT5"
expect "Besu uses 5 validators" "$(validators_from_besu)" "$WANT5"
expect_blocks_advance "with 5 validators"

# QBFT rotates the proposer, so within a few rounds node5 must propose a block. That proves
# it is taking part in consensus, not just listed.
PROPOSED=""
for _ in $(seq 1 30); do
  head="$(cast block-number)"
  for ((b = ADDED_AT + 1; b <= head; b++)); do
    if [[ "$(lower "$(cast block "$b" --field miner)")" == "$(lower "$NODE5")" ]]; then
      PROPOSED="$b"
      break 2
    fi
  done
  sleep 2
done
[[ -n "$PROPOSED" ]] || die "node5 proposed no block after being added"
ok "node5 proposed block $PROPOSED"

step "Remove node5: Safe schedules, delay, execute"
REMOVE="$(cast calldata 'removeValidator(address)' "$NODE5")"
SALT="$(cast keccak "remove-node5-$RUN_ID")"
OPERATION="$(timelock_schedule "$TIMELOCK" "$SAFE" "$VALIDATOR_SET" "$REMOVE" "$ZERO_BYTES32" "$SALT" safe-owner-1 safe-owner-2)"
ok "scheduled, operation $OPERATION"
timelock_wait_ready "$TIMELOCK" "$OPERATION"
timelock_execute "$TIMELOCK" "$VALIDATOR_SET" "$REMOVE" "$ZERO_BYTES32" "$SALT"

WANT4="$(for n in 1 2 3 4; do printf '%s\n' "$(<"$ROOT/network/nodes/node$n/address")"; done | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
wait_for_blocks 2
expect "contract reports 4 validators" "$(validators_from_contract)" "$WANT4"
expect "Besu uses 4 validators" "$(validators_from_besu)" "$WANT4"
expect_blocks_advance "back to 4 validators"

step "Stop node5"
"${COMPOSE[@]}" stop node5 >/dev/null 2>&1
"${COMPOSE[@]}" rm -f node5 >/dev/null 2>&1
expect_blocks_advance "after node5 stopped"

echo
echo "validator add/remove integration run passed"
