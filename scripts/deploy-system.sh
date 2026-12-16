#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Deploy the application contracts and set up a demo seller and buyer.
#
# Usage: scripts/deploy-system.sh [--redeploy]
#
# Without --redeploy the script does nothing if the contracts are already deployed. With it,
# a fresh set is deployed and recorded; the old contracts stay on-chain, unused. Needed after
# a contract's code changes.
#
# Requires scripts/deploy-governance.sh to have completed.
#
#   1. Deploy IdentityRegistry, Compliance, BondToken, TokenisedDeposit and DvP, each owned
#      by the governance timelock.
#   2. Governance (Safe 2-of-3, then the timelock delay) runs one batch: bind the bond to
#      its compliance contract and appoint the KYC agent, token agent, cash issuer and DvP
#      operator. The deployer has no role on any contract.
#   3. The agents onboard the demo participants: identities for seller and buyer, bonds
#      minted to the seller, both accounts approved by the bank, cash minted to the buyer.
#   4. Seller and buyer approve the DvP contract to move their bonds and cash.
# Addresses are written to deployments/<network>.json for the settlement service.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

TIMELOCK="$(get_deployment '.timelock')"
SAFE="$(get_deployment '.safe.governanceSafe')"
[[ -n "$TIMELOCK" && -n "$SAFE" ]] || die "governance is not deployed; run scripts/deploy-governance.sh"
SELLER="$(key_address seller)"
BUYER="$(key_address buyer)"
SELLER_BONDS=1000
BUYER_CASH=100000000   # 1,000,000.00 in pence
UINT_MAX="$(cast max-uint)"

REDEPLOY=false
[[ "${1:-}" == "--redeploy" ]] && REDEPLOY=true
if ! $REDEPLOY && [[ -n "$(get_deployment '.contracts.dvp')" && "$(cast code "$(get_deployment '.contracts.dvp')")" != "0x" ]]; then
  echo "application contracts are already deployed; nothing to do"
  exit 0
fi

step "Deploy the application contracts (owner: timelock)"
(cd "$ROOT" && TIMELOCK="$TIMELOCK" forge script script/DeploySystem.s.sol \
  --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --legacy --with-gas-price 0 --broadcast --slow >/dev/null) || die "deployment failed"
RUN="$ROOT/broadcast/DeploySystem.s.sol/$CHAIN_ID/run-latest.json"
address_of() {
  cast to-check-sum-address "$(jq -r --arg n "$1" '.transactions[] | select(.contractName == $n) | .contractAddress' "$RUN")"
}
REGISTRY="$(address_of IdentityRegistry)"
COMPLIANCE="$(address_of Compliance)"
BOND="$(address_of BondToken)"
CASH="$(address_of TokenisedDeposit)"
DVP="$(address_of DvP)"
for pair in "identityRegistry $REGISTRY" "compliance $COMPLIANCE" "bond $BOND" "cash $CASH" "dvp $DVP"; do
  name="${pair%% *}"
  address="${pair#* }"
  [[ "$(cast code "$address")" != "0x" ]] || die "no code at $name $address"
  expect "$name owner" "$(cast call "$address" 'owner()(address)')" "$TIMELOCK"
  set_deployment ".contracts.$name" "$address"
done
PER_TX_GAS_LIMIT="$(jq -r '.config.qbft.pertxgaslimit' "$ROOT/network/genesis.json")"
MAX_GAS="$(jq -r '[.receipts[].gasUsed | ltrimstr("0x") | explode | reduce .[] as $c (0; . * 16 + (if $c > 96 then $c - 87 elif $c > 64 then $c - 55 else $c - 48 end))] | max' "$RUN")"
[[ "$MAX_GAS" -lt "$PER_TX_GAS_LIMIT" ]] || die "a deployment used $MAX_GAS gas, over the per-transaction cap"
ok "largest deployment used $MAX_GAS gas (cap $PER_TX_GAS_LIMIT)"
expect "DvP bond token" "$(cast call "$DVP" 'bond()(address)')" "$BOND"
expect "DvP cash token" "$(cast call "$DVP" 'cash()(address)')" "$CASH"

step "Governance batch: bind compliance and appoint agents"
timelock_batch "$TIMELOCK" "$SAFE" "$(cast keccak "system-setup-$DVP")" safe-owner-1 safe-owner-2 -- \
  "$COMPLIANCE" "$(cast calldata 'bindToken(address)' "$BOND")" \
  "$REGISTRY" "$(cast calldata 'addAgent(address)' "$(key_address kyc-agent)")" \
  "$BOND" "$(cast calldata 'addAgent(address)' "$(key_address token-agent)")" \
  "$CASH" "$(cast calldata 'addAgent(address)' "$(key_address issuer)")" \
  "$DVP" "$(cast calldata 'addAgent(address)' "$(key_address operator)")"
expect "compliance bound to the bond" "$(cast call "$COMPLIANCE" 'token()(address)')" "$BOND"
expect "KYC agent appointed" "$(cast call "$REGISTRY" 'isAgent(address)(bool)' "$(key_address kyc-agent)")" "true"
expect "token agent appointed" "$(cast call "$BOND" 'isAgent(address)(bool)' "$(key_address token-agent)")" "true"
expect "issuer appointed" "$(cast call "$CASH" 'isAgent(address)(bool)' "$(key_address issuer)")" "true"
expect "operator appointed" "$(cast call "$DVP" 'isAgent(address)(bool)' "$(key_address operator)")" "true"
expect "deployer has no role on the bond" "$(cast call "$BOND" 'isAgent(address)(bool)' "$(key_address deployer)")" "false"

step "Onboard the demo seller and buyer"
KYC_EXPIRY="$(( $(cast block latest --field timestamp) + 365 * 24 * 3600 ))"
send_as kyc-agent "$REGISTRY" 'registerIdentity(address,uint16,uint64)' "$SELLER" 826 "$KYC_EXPIRY" >/dev/null
send_as kyc-agent "$REGISTRY" 'registerIdentity(address,uint16,uint64)' "$BUYER" 826 "$KYC_EXPIRY" >/dev/null
send_as token-agent "$BOND" 'mint(address,uint256)' "$SELLER" "$SELLER_BONDS" >/dev/null
send_as issuer "$CASH" 'setAllowed(address,bool)' "$SELLER" true >/dev/null
send_as issuer "$CASH" 'setAllowed(address,bool)' "$BUYER" true >/dev/null
send_as issuer "$CASH" 'mint(address,uint256)' "$BUYER" "$BUYER_CASH" >/dev/null
# Standing allowances keep the demo simple; approving the exact amount per trade is safer.
send_as seller "$BOND" 'approve(address,uint256)' "$DVP" "$UINT_MAX" >/dev/null
send_as buyer "$CASH" 'approve(address,uint256)' "$DVP" "$UINT_MAX" >/dev/null
expect "seller bonds" "$(cast call "$BOND" 'balanceOf(address)(uint256)' "$SELLER" | awk '{print $1}')" "$SELLER_BONDS"
expect "buyer cash" "$(cast call "$CASH" 'balanceOf(address)(uint256)' "$BUYER" | awk '{print $1}')" "$BUYER_CASH"
expect "buyer is a verified investor" "$(cast call "$REGISTRY" 'isVerified(address)(bool)' "$BUYER")" "true"

echo
echo "system deployed; addresses in $DEPLOYMENTS"
jq '.contracts' "$DEPLOYMENTS"
