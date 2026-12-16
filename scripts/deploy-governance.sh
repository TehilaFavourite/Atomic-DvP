#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Deploy the governance stack and hand the validator set over to it.
#
# Usage: scripts/deploy-governance.sh
#
# Run straight after the network's first start, before anything else is deployed: until
# this finishes, the temporary genesis owner controls the validator set alone.
#
#   1. Deploy the official Safe v1.5.0 singleton and proxy factory from Safe's published
#      artifacts, and check the deployed code against the published code hashes.
#   2. Create the 2-of-3 governance Safe and read back its singleton, owners and threshold.
#   3. Deploy the TimelockController (Safe = only proposer and canceller, open executor,
#      self-administered, setup admin renounced).
#   4. Handover: the genesis owner nominates the timelock; the Safe schedules
#      `acceptOwnership()`; after the delay anyone executes it.
#   5. Check that the timelock owns the validator set and the genesis owner has no power.
#   6. Regenerate the account allowlist without the genesis owner, restart the nodes one at
#      a time to load it, and check every node now refuses the genesis owner's transactions.
#
# Along the way it tests against the live network: one Safe signature is not enough, an
# operation cannot execute before its delay, and the genesis owner's calls revert afterwards.
# Addresses and transaction hashes are written to deployments/<network>.json.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ARTIFACTS="$ROOT/network/safe-artifacts"
MIN_DELAY="$(jq -r '.timelockMinDelaySeconds' "$CONFIG")"
GENESIS_OWNER="$(key_address genesis-owner)"
DEPLOYER="$(key_address deployer)"
PER_TX_GAS_LIMIT="$(jq -r '.config.qbft.pertxgaslimit' "$ROOT/network/genesis.json")"
OWNERS=("$(key_address safe-owner-1)" "$(key_address safe-owner-2)" "$(key_address safe-owner-3)")

step "Preflight"
expect "chain ID" "$(cast chain-id --rpc-url "$RPC_URL")" "$CHAIN_ID"
CURRENT_OWNER="$(cast call "$VALIDATOR_SET" 'owner()(address)')"
if [[ -n "$(get_deployment '.timelock')" && "$(lower "$CURRENT_OWNER")" == "$(lower "$(get_deployment '.timelock')")" ]]; then
  echo "governance is already deployed and owns the validator set; nothing to do"
  exit 0
fi
expect "validator set owner is the genesis owner" "$(lower "$CURRENT_OWNER")" "$(lower "$GENESIS_OWNER")"
rm -f "$DEPLOYMENTS"   # a fresh chain: discard addresses from an earlier one

step "Safe v1.5.0 singleton and proxy factory, from published artifacts"
"$ROOT/scripts/fetch-safe-artifacts.sh"
deploy_artifact() {
  local name="$1" receipt address code_hash gas_used
  receipt="$(cast send --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
    --legacy --gas-price 0 --json --create "$(jq -r '.bytecode' "$ARTIFACTS/$name.json")")"
  [[ "$(jq -r '.status' <<<"$receipt")" == "0x1" ]] || die "$name deployment reverted"
  address="$(jq -r '.contractAddress' <<<"$receipt")"
  code_hash="$(cast keccak "$(cast code --rpc-url "$RPC_URL" "$address")")"
  expect "$name deployed code hash" "$code_hash" "$(jq -r ".codeHash.$name" "$ARTIFACTS/code-hashes.json")" >&2
  gas_used="$(cast to-dec "$(jq -r '.gasUsed' <<<"$receipt")")"
  echo "      $name at $address, gas used $gas_used" >&2
  # The largest deployments must fit under the per-transaction gas cap (EIP-7825).
  [[ "$gas_used" -lt "$PER_TX_GAS_LIMIT" ]] || die "$name deployment used $gas_used gas, over the cap"
  set_deployment ".safe.${name}" "$address"
  set_deployment ".transactions.deploy${name}" "$(jq -r '.transactionHash' <<<"$receipt")"
  printf '%s' "$address"
}
SINGLETON="$(deploy_artifact Safe)"
FACTORY="$(deploy_artifact SafeProxyFactory)"
set_deployment '.safe.release' "v1.5.0"

step "2-of-3 governance Safe"
# setup(owners, threshold, to, data, fallbackHandler, paymentToken, payment, paymentReceiver):
# no module setup call, no fallback handler, no payment.
INITIALIZER="$(cast calldata 'setup(address[],uint256,address,bytes,address,address,uint256,address)' \
  "[${OWNERS[0]},${OWNERS[1]},${OWNERS[2]}]" 2 "$ZERO_ADDRESS" 0x "$ZERO_ADDRESS" "$ZERO_ADDRESS" 0 "$ZERO_ADDRESS")"
RECEIPT="$(send_as deployer "$FACTORY" 'createProxyWithNonce(address,bytes,uint256)' "$SINGLETON" "$INITIALIZER" 0)"
# ProxyCreation(address indexed proxy, address singleton): the proxy is the first indexed topic.
PROXY_CREATION="$(cast sig-event 'ProxyCreation(address,address)')"
SAFE="$(jq -r --arg t "$PROXY_CREATION" '.logs[] | select(.topics[0] == $t) | .topics[1]' <<<"$RECEIPT" \
  | head -n 1 | sed 's/^0x000000000000000000000000/0x/')"
[[ "$SAFE" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "could not find the ProxyCreation event"
SAFE="$(cast to-check-sum-address "$SAFE")"
set_deployment '.safe.governanceSafe' "$SAFE"
set_deployment '.transactions.createGovernanceSafe' "$(jq -r '.transactionHash' <<<"$RECEIPT")"

# A Safe proxy stores its singleton address in storage slot 0.
expect "Safe proxy singleton" \
  "$(lower "0x$(cast storage --rpc-url "$RPC_URL" "$SAFE" 0 | tail -c 41)")" "$(lower "$SINGLETON")"
expect "Safe threshold" "$(cast call "$SAFE" 'getThreshold()(uint256)')" "2"
expect "Safe owners" \
  "$(cast call "$SAFE" 'getOwners()(address[])' | tr -d '[] ' | tr ',' '\n' | tr 'A-F' 'a-f' | sort | tr '\n' ' ')" \
  "$(printf '%s\n' "${OWNERS[@]}" | tr 'A-F' 'a-f' | sort | tr '\n' ' ')"
expect "Safe version" "$(cast call "$SAFE" 'VERSION()(string)' | tr -d '"')" "1.5.0"

step "TimelockController (delay ${MIN_DELAY}s)"
(cd "$ROOT" && SAFE="$SAFE" TIMELOCK_MIN_DELAY="$MIN_DELAY" forge script script/DeployTimelock.s.sol \
  --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --legacy --with-gas-price 0 --broadcast --slow >/dev/null) || die "timelock deployment failed"
RUN="$ROOT/broadcast/DeployTimelock.s.sol/$CHAIN_ID/run-latest.json"
TIMELOCK="$(cast to-check-sum-address "$(jq -r '.transactions[] | select(.transactionType == "CREATE") | .contractAddress' "$RUN")")"
set_deployment '.timelock' "$TIMELOCK"
set_deployment '.transactions.deployTimelock' "$(jq -r '.receipts[0].transactionHash' "$RUN")"
echo "      timelock at $TIMELOCK, deployment gas used $(cast to-dec "$(jq -r '.receipts[0].gasUsed' "$RUN")")"

ADMIN_ROLE="$ZERO_BYTES32"
PROPOSER_ROLE="$(cast call "$TIMELOCK" 'PROPOSER_ROLE()(bytes32)')"
CANCELLER_ROLE="$(cast call "$TIMELOCK" 'CANCELLER_ROLE()(bytes32)')"
EXECUTOR_ROLE="$(cast call "$TIMELOCK" 'EXECUTOR_ROLE()(bytes32)')"
has_role() { cast call "$TIMELOCK" 'hasRole(bytes32,address)(bool)' "$1" "$2"; }
expect "min delay" "$(cast call "$TIMELOCK" 'getMinDelay()(uint256)' | awk '{print $1}')" "$MIN_DELAY"
expect "Safe is proposer" "$(has_role "$PROPOSER_ROLE" "$SAFE")" "true"
expect "Safe is canceller" "$(has_role "$CANCELLER_ROLE" "$SAFE")" "true"
expect "executor role is open (zero address)" "$(has_role "$EXECUTOR_ROLE" "$ZERO_ADDRESS")" "true"
expect "timelock administers itself" "$(has_role "$ADMIN_ROLE" "$TIMELOCK")" "true"
expect "deployer is not admin" "$(has_role "$ADMIN_ROLE" "$DEPLOYER")" "false"
expect "deployer is not proposer" "$(has_role "$PROPOSER_ROLE" "$DEPLOYER")" "false"

step "Handover: genesis owner nominates the timelock"
RECEIPT="$(send_as genesis-owner "$VALIDATOR_SET" 'transferOwnership(address)' "$TIMELOCK")"
set_deployment '.transactions.nominateTimelock' "$(jq -r '.transactionHash' <<<"$RECEIPT")"
expect "pending owner" "$(cast call "$VALIDATOR_SET" 'pendingOwner()(address)')" "$TIMELOCK"

step "Handover: the Safe schedules acceptOwnership() on the timelock"
ACCEPT="$(cast calldata 'acceptOwnership()')"
SALT="$(cast keccak 'handover')"
SCHEDULE="$(cast calldata 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' \
  "$VALIDATOR_SET" 0 "$ACCEPT" "$ZERO_BYTES32" "$SALT" "$MIN_DELAY")"

# Test: one signature must not be enough for a 2-of-3 Safe.
ONE_SIG="$(safe_signatures "$SAFE" "$TIMELOCK" "$SCHEDULE" safe-owner-1)"
if MSG="$(reverts "$DEPLOYER" "$SAFE" \
  'execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)' \
  "$TIMELOCK" 0 "$SCHEDULE" 0 0 0 0 "$ZERO_ADDRESS" "$ZERO_ADDRESS" "$ONE_SIG")"; then
  ok "one Safe signature is rejected ($MSG)"
else
  die "the Safe accepted a transaction with one signature"
fi
# Test: nobody but the Safe can schedule.
if MSG="$(reverts "$DEPLOYER" "$TIMELOCK" 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' \
  "$VALIDATOR_SET" 0 "$ACCEPT" "$ZERO_BYTES32" "$SALT" "$MIN_DELAY")"; then
  ok "scheduling without the Safe is rejected"
else
  die "the timelock let a non-proposer schedule"
fi

OPERATION="$(timelock_schedule "$TIMELOCK" "$SAFE" "$VALIDATOR_SET" "$ACCEPT" "$ZERO_BYTES32" "$SALT" safe-owner-1 safe-owner-3)"
ok "scheduled with two signatures, operation $OPERATION"

# Test: the operation cannot execute before its delay has passed.
if MSG="$(reverts "$DEPLOYER" "$TIMELOCK" 'execute(address,uint256,bytes,bytes32,bytes32)' \
  "$VALIDATOR_SET" 0 "$ACCEPT" "$ZERO_BYTES32" "$SALT")"; then
  ok "execution before the delay is rejected"
else
  die "the timelock executed an operation before its delay"
fi
expect "owner is still the genesis owner during the delay" \
  "$(lower "$(cast call "$VALIDATOR_SET" 'owner()(address)')")" "$(lower "$GENESIS_OWNER")"

timelock_wait_ready "$TIMELOCK" "$OPERATION"
# Test: altered calldata is a different, unscheduled operation, even once the real one is ready.
if MSG="$(reverts "$DEPLOYER" "$TIMELOCK" 'execute(address,uint256,bytes,bytes32,bytes32)' \
  "$VALIDATOR_SET" 0 "$(cast calldata 'addValidator(address)' "$DEPLOYER")" "$ZERO_BYTES32" "$SALT")"; then
  ok "execution with altered calldata is rejected"
else
  die "the timelock executed calldata that was never scheduled"
fi

step "Handover: execute (any account may; the deployer does)"
timelock_execute "$TIMELOCK" "$VALIDATOR_SET" "$ACCEPT" "$ZERO_BYTES32" "$SALT"
expect "validator set owner is the timelock" "$(cast call "$VALIDATOR_SET" 'owner()(address)')" "$TIMELOCK"
expect "no pending owner" "$(cast call "$VALIDATOR_SET" 'pendingOwner()(address)')" "$ZERO_ADDRESS"
set_deployment '.validatorSet' "$VALIDATOR_SET"

step "The genesis owner has lost control"
for call in "addValidator(address) $DEPLOYER" "removeValidator(address) $DEPLOYER" "transferOwnership(address) $GENESIS_OWNER"; do
  # shellcheck disable=SC2086
  if MSG="$(reverts "$GENESIS_OWNER" "$VALIDATOR_SET" $call)"; then
    ok "genesis owner: ${call%% *} reverts"
  else
    die "genesis owner can still call ${call%% *}"
  fi
done
expect "blocks still being produced" "$( b1="$(cast block-number)"; sleep 5; b2="$(cast block-number)"; [[ "$b2" -gt "$b1" ]] && echo yes || echo no )" "yes"

step "Take the genesis owner off the account allowlist"
# It had to be allowed to send the nomination above. Its job is over, so the allowlist is
# regenerated without it and every node is restarted, one at a time, to load the new file.
set_deployment '.handover' "complete"
"$ROOT/scripts/gen-permissions.sh"
rolling_restart_nodes
for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
  if OUT="$(cast send --rpc-url "$url" --keystore "$KEYS/genesis-owner" --password-file "$KEYS/.password" \
    --legacy --gas-price 0 --gas-limit 200000 "$GENESIS_OWNER" --value 0 2>&1)"; then
    die "$url still accepts transactions from the genesis owner"
  fi
  grep -q "Sender account not authorized to send transactions" <<<"$OUT" || die "unexpected error from $url: $OUT"
  ok "$url refuses the genesis owner"
done
expect "blocks still being produced" "$( b1="$(cast block-number)"; sleep 5; b2="$(cast block-number)"; [[ "$b2" -gt "$b1" ]] && echo yes || echo no )" "yes"

echo
echo "governance deployed; addresses in $DEPLOYMENTS"
jq '{safe, timelock, validatorSet}' "$DEPLOYMENTS"
