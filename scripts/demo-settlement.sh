#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run the settlement service against the live network and check it never settles twice.
#
# Usage: scripts/demo-settlement.sh
#
# Requires scripts/deploy-system.sh to have completed. Each run uses fresh order ids, so the
# script can be repeated.
#
#   1. The service matches one sell order against two buy orders: trade A (6 bonds) and
#      trade B (4 bonds). First run: it proposes both and stops, because nobody has affirmed.
#   2. Seller and buyer affirm trade A. For trade B the seller affirms, then the buyer
#      cancels: a party changing its mind after the other has affirmed.
#   3. Second run (a restart): the service settles trade A and leaves trade B alone.
#      Balances move by exactly trade A.
#   4. Third run (another restart): nothing is sent. The operator's nonce and every balance
#      are unchanged.
#   5. A direct second settle of trade A reverts with WrongState.
#   6. With the node unreachable the service retries with backoff, then exits with an error
#      and sends nothing.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

DVP="$(get_deployment '.contracts.dvp')"
BOND="$(get_deployment '.contracts.bond')"
CASH="$(get_deployment '.contracts.cash')"
[[ -n "$DVP" && -n "$BOND" && -n "$CASH" ]] || die "application contracts are not deployed; run scripts/deploy-system.sh"
SELLER="$(key_address seller)"
BUYER="$(key_address buyer)"
OPERATOR="$(key_address operator)"

PRICE=9850
QTY_A=6
QTY_B=4
RUN_ID="$(date +%s)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ORDERS="$WORK/orders.json"
jq -n --arg s "$SELLER" --arg b "$BUYER" --arg run "$RUN_ID" \
  --argjson price "$PRICE" --argjson a "$QTY_A" --argjson bq "$QTY_B" '[
    {id: ("sell-" + $run),   side: "sell", account: $s, quantity: ($a + $bq), price: $price},
    {id: ("buy-a-" + $run),  side: "buy",  account: $b, quantity: $a,         price: ($price + 50)},
    {id: ("buy-b-" + $run),  side: "buy",  account: $b, quantity: $bq,        price: $price}
  ]' >"$ORDERS"

step "Build the settlement service"
cargo build --release --quiet --manifest-path "$ROOT/service/Cargo.toml"
SERVICE="$ROOT/service/target/release/settlement-service"
service() { (cd "$ROOT" && "$SERVICE" --orders "$ORDERS" "$@"); }

balance() { cast call "$1" 'balanceOf(address)(uint256)' "$2" | awk '{print $1}'; }
state_of() { cast call "$DVP" 'stateOf(bytes32)(uint8)' "$1"; }
nonce_of() { cast nonce "$1"; }
snapshot() { echo "$(balance "$BOND" "$SELLER") $(balance "$BOND" "$BUYER") $(balance "$CASH" "$SELLER") $(balance "$CASH" "$BUYER")"; }

DRY="$(service --dry-run)"
echo "$DRY"
ID_A="$(awk -v o="buy=buy-a-$RUN_ID" '$2 == "trade" && $5 == o {print $3}' <<<"$DRY")"
ID_B="$(awk -v o="buy=buy-b-$RUN_ID" '$2 == "trade" && $5 == o {print $3}' <<<"$DRY")"
[[ "$ID_A" =~ ^0x[0-9a-f]{64}$ && "$ID_B" =~ ^0x[0-9a-f]{64}$ ]] || die "could not read trade ids from the dry run"
expect "dry run touches nothing: trade A state" "$(state_of "$ID_A")" "0"

read -r BOND_S0 BOND_B0 CASH_S0 CASH_B0 <<<"$(snapshot)"
echo "before: seller bonds=$BOND_S0 cash=$CASH_S0, buyer bonds=$BOND_B0 cash=$CASH_B0"

step "Run 1: propose both trades, then stop because nobody has affirmed"
rc=0
service --max-wait-secs 6 || rc=$?
expect "service exit code (2 = trades still waiting on the parties)" "$rc" "2"
expect "trade A is Proposed" "$(state_of "$ID_A")" "1"
expect "trade B is Proposed" "$(state_of "$ID_B")" "1"
expect "no balance moved" "$(snapshot)" "$BOND_S0 $BOND_B0 $CASH_S0 $CASH_B0"
out="$(reverts "$OPERATOR" "$DVP" 'settle(bytes32)' "$ID_A")" || die "settle before affirmation did not revert"
ok "operator cannot settle an unaffirmed trade: $out"
out="$(reverts "$OPERATOR" "$DVP" 'affirm(bytes32)' "$ID_A")" || die "operator affirm did not revert"
ok "operator cannot affirm for a party: $out"

step "Parties act: both affirm trade A; seller affirms trade B, then the buyer cancels it"
send_as seller "$DVP" 'affirm(bytes32)' "$ID_A" >/dev/null
send_as buyer "$DVP" 'affirm(bytes32)' "$ID_A" >/dev/null
send_as seller "$DVP" 'affirm(bytes32)' "$ID_B" >/dev/null
send_as buyer "$DVP" 'cancel(bytes32)' "$ID_B" >/dev/null
expect "trade A is Affirmed" "$(state_of "$ID_A")" "2"
expect "trade B is Cancelled" "$(state_of "$ID_B")" "4"

step "Run 2 (restart): settle trade A, leave trade B alone"
service --max-wait-secs 60
CASH_A=$((QTY_A * PRICE))
expect "trade A is Settled" "$(state_of "$ID_A")" "3"
expect "trade B is still Cancelled" "$(state_of "$ID_B")" "4"
AFTER="$((BOND_S0 - QTY_A)) $((BOND_B0 + QTY_A)) $((CASH_S0 + CASH_A)) $((CASH_B0 - CASH_A))"
expect "balances moved by exactly trade A (seller bonds, buyer bonds, seller cash, buyer cash)" "$(snapshot)" "$AFTER"

step "Run 3 (restart again): nothing left to do, nothing sent"
NONCE_BEFORE="$(nonce_of "$OPERATOR")"
OUT3="$(service --max-wait-secs 60)"
echo "$OUT3"
expect "operator nonce unchanged (no transaction sent)" "$(nonce_of "$OPERATOR")" "$NONCE_BEFORE"
expect "balances unchanged" "$(snapshot)" "$AFTER"
grep -q "result $ID_A Settled proposedNow=false settledNow=false" <<<"$OUT3" || die "run 3 did not report trade A as already settled"
ok "run 3 reports trade A as already settled"

step "A direct second settle reverts"
out="$(reverts "$OPERATOR" "$DVP" 'settle(bytes32)' "$ID_A")" || die "second settle did not revert"
ok "second settle rejected: $out"
out="$(reverts "$OPERATOR" "$DVP" 'propose(bytes32,address,address,uint256,uint256,uint64)' \
  "$ID_A" "$SELLER" "$BUYER" "$QTY_A" "$CASH_A" 9999999999)" || die "re-propose did not revert"
ok "the same trade id cannot be proposed again: $out"

step "Node unreachable: retry with backoff, then fail without sending"
rc=0
OUT_DOWN="$(service --rpc-url http://127.0.0.1:1 --max-wait-secs 5 2>&1)" || rc=$?
echo "$OUT_DOWN" | tail -n 8
expect "service exit code when the node is down" "$rc" "1"
RETRIES="$(grep -c 'retry [0-9]* in' <<<"$OUT_DOWN" || true)"
[[ "$RETRIES" -ge 1 ]] || die "expected at least one retry"
ok "retried $RETRIES times before giving up"
expect "balances unchanged" "$(snapshot)" "$AFTER"

echo
echo "Settlement demo passed: trade A settled exactly once across three runs."
