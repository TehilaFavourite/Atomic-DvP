#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run the settlement service against the live network and check it never settles twice.
#
# Usage: scripts/demo-settlement.sh
#
# Requires scripts/deploy-system.sh to have completed. Each run uses fresh order ids, so the
# script can be repeated.
#
#   1. Four orders: sell A and buy A (6 bonds), sell B and buy B (4 bonds). First run: the
#      service proposes trade A and trade B and stops, because nobody has affirmed.
#   2. Seller and buyer affirm trade A. For trade B the seller affirms, then the buyer
#      cancels: a party changing its mind after the other has affirmed.
#   3. Second run (a restart): the service settles trade A and leaves trade B alone.
#      Balances move by exactly trade A.
#   4. Third run (another restart): nothing is sent. The operator's nonce and every balance
#      are unchanged.
#   5. The orders file is reordered and edited: buy A is replaced by a new buy on the same
#      terms, and buy B's price is changed. Fourth run: sell A and sell B are already used,
#      so nothing is proposed and nothing moves. Proposing by hand with a used order id
#      reverts with OrderAlreadyUsed.
#   6. A new sell order is added. Fifth run: it matches the edited buy B as a new
#      instruction, which is only Proposed: an edited order is a new order and needs the
#      parties to affirm again.
#   7. A direct second settle of trade A reverts with WrongState.
#   8. With the node unreachable the service retries with backoff, then exits with an error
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

# A fresh 32-byte nonce: what makes an order unique even if its terms repeat.
new_nonce() { printf '0x%s' "$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"; }
# order <ref> <side> <account> <quantity> <price> [nonce]: one order as JSON.
order() {
  jq -n --arg ref "$1-$RUN_ID" --arg side "$2" --arg account "$3" --argjson quantity "$4" \
    --argjson price "$5" --arg nonce "${6:-$(new_nonce)}" \
    '{ref: $ref, side: $side, account: $account, quantity: $quantity, price: $price, nonce: $nonce}'
}
SELL_A="$(order sell-a sell "$SELLER" "$QTY_A" "$PRICE")"
BUY_A="$(order buy-a buy "$BUYER" "$QTY_A" $((PRICE + 50)))"
SELL_B="$(order sell-b sell "$SELLER" "$QTY_B" "$PRICE")"
BUY_B="$(order buy-b buy "$BUYER" "$QTY_B" "$PRICE")"
# write_orders <order json>...: replace the orders file with these orders, in this sequence.
write_orders() { printf '%s\n' "$@" | jq -s '.' >"$ORDERS"; }
write_orders "$SELL_A" "$BUY_A" "$SELL_B" "$BUY_B"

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
# trade_id <service output> <sell ref> <buy ref>, order_id <service output> <ref>
trade_id() { awk -v s="sell=$2-$RUN_ID" -v b="buy=$3-$RUN_ID" '$2 == "trade" && $4 == s && $5 == b {print $3}' <<<"$1"; }
order_id() { awk -v r="ref=$2-$RUN_ID" '$2 == "order" && $4 == r {print $3}' <<<"$1"; }
ID_A="$(trade_id "$DRY" sell-a buy-a)"
ID_B="$(trade_id "$DRY" sell-b buy-b)"
[[ "$ID_A" =~ ^0x[0-9a-f]{64}$ && "$ID_B" =~ ^0x[0-9a-f]{64}$ ]] || die "could not read trade ids from the dry run"
ORDER_SELL_A="$(order_id "$DRY" sell-a)"
ORDER_BUY_A="$(order_id "$DRY" buy-a)"
[[ "$ORDER_SELL_A" =~ ^0x[0-9a-f]{64}$ ]] || die "could not read order ids from the dry run"
expect "dry run touches nothing: trade A state" "$(state_of "$ID_A")" "0"
expect "sell A is unused" "$(cast call "$DVP" 'instructionOfOrder(bytes32)(bytes32)' "$ORDER_SELL_A")" "$ZERO_BYTES32"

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

step "Run 4: the orders file is reordered and edited; no order fills twice"
# Buy A is deleted and a new buy on the same terms takes its place. Matching on the file
# alone would pair it with sell A, which has already settled. Buy B's price is raised,
# keeping its nonce: matching on the file alone would pair it with sell B, whose trade was
# cancelled. The file is also written in a different sequence.
BUY_A2="$(order buy-a2 buy "$BUYER" "$QTY_A" $((PRICE + 50)))"
BUY_B_EDITED="$(jq --argjson p $((PRICE + 50)) '.price = $p' <<<"$BUY_B")"
write_orders "$BUY_B_EDITED" "$BUY_A2" "$SELL_B" "$SELL_A"
FILE_ONLY="$(service --dry-run)"
ID_A2="$(trade_id "$FILE_ONLY" sell-a buy-a2)"
[[ "$ID_A2" =~ ^0x[0-9a-f]{64}$ && "$ID_A2" != "$ID_A" ]] || die "expected the file alone to re-match sell A under a new trade id"
ok "from the file alone, sell A would be matched again, as $ID_A2"
ORDER_BUY_A2="$(order_id "$FILE_ONLY" buy-a2)"
NONCE_BEFORE="$(nonce_of "$OPERATOR")"
OUT4="$(service --max-wait-secs 60)"
echo "$OUT4"
grep -q "order $ORDER_SELL_A (sell-a-$RUN_ID) already used by instruction $ID_A; left out" <<<"$OUT4" \
  || die "run 4 did not leave out the used sell order"
grep -q "^info  0 trades$" <<<"$OUT4" || die "run 4 planned a trade"
ok "the service left out the used orders and planned no trade"
expect "operator nonce unchanged (no transaction sent)" "$(nonce_of "$OPERATOR")" "$NONCE_BEFORE"
expect "re-matched trade does not exist" "$(state_of "$ID_A2")" "0"
expect "balances unchanged" "$(snapshot)" "$AFTER"
expect "sell A still belongs to trade A" "$(cast call "$DVP" 'instructionOfOrder(bytes32)(bytes32)' "$ORDER_SELL_A")" "$ID_A"
# The contract is what guarantees it: proposing the re-match by hand is refused.
out="$(reverts "$OPERATOR" "$DVP" 'propose(bytes32,bytes32,bytes32,address,address,uint256,uint256,uint64)' \
  "$ID_A2" "$ORDER_SELL_A" "$ORDER_BUY_A2" "$SELLER" "$BUYER" "$QTY_A" "$CASH_A" 9999999999)" \
  || die "proposing with a used order id did not revert"
grep -q "0x$(cast sig 'OrderAlreadyUsed(bytes32,bytes32)' | sed 's/^0x//')" <<<"$out" || die "expected OrderAlreadyUsed, got: $out"
ok "the contract refuses a second instruction for sell A (OrderAlreadyUsed)"

step "Run 5: a new sell order matches the edited buy as a new instruction, which needs consent"
SELL_C="$(order sell-c sell "$SELLER" "$QTY_B" "$PRICE")"
write_orders "$SELL_C" "$BUY_B_EDITED" "$BUY_A2" "$SELL_B" "$SELL_A"
rc=0
OUT5="$(service --max-wait-secs 6)" || rc=$?
echo "$OUT5"
ID_C="$(trade_id "$OUT5" sell-c buy-b)"
[[ "$ID_C" =~ ^0x[0-9a-f]{64}$ ]] || die "expected the new sell to match the edited buy"
expect "service exit code (2 = waiting on the parties)" "$rc" "2"
expect "the new instruction is only Proposed" "$(state_of "$ID_C")" "1"
expect "balances unchanged" "$(snapshot)" "$AFTER"
send_as seller "$DVP" 'cancel(bytes32)' "$ID_C" >/dev/null
ok "seller cancelled the new instruction; the demo leaves nothing pending"

step "A direct second settle reverts"
out="$(reverts "$OPERATOR" "$DVP" 'settle(bytes32)' "$ID_A")" || die "second settle did not revert"
ok "second settle rejected: $out"
out="$(reverts "$OPERATOR" "$DVP" 'propose(bytes32,bytes32,bytes32,address,address,uint256,uint256,uint64)' \
  "$ID_A" "$ORDER_SELL_A" "$ORDER_BUY_A" "$SELLER" "$BUYER" "$QTY_A" "$CASH_A" 9999999999)" || die "re-propose did not revert"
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
echo "Settlement demo passed: trade A settled exactly once across five runs, and no order was used twice."
