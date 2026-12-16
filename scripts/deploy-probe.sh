#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Deploy the Probe test contract with a Foundry broadcast script and verify the result.
#
# Usage: scripts/deploy-probe.sh
#
# Proves the deployment workflow end to end: RPC URL from network config, deployer key from
# an encrypted keystore, a broadcast script, then post-deployment checks (the address has
# code, and a known value reads back). The address is recorded in deployments/<network>.json.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# A value that is different on every run, so a stale contract cannot pass the read-back.
VALUE="$(date +%s)"

step "Deploy Probe($VALUE)"
(cd "$ROOT" && PROBE_VALUE="$VALUE" forge script script/DeployProbe.s.sol \
  --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --legacy --with-gas-price 0 --broadcast >/dev/null) || die "probe deployment failed"
RUN="$ROOT/broadcast/DeployProbe.s.sol/$CHAIN_ID/run-latest.json"
PROBE="$(cast to-check-sum-address "$(jq -r '.transactions[0].contractAddress' "$RUN")")"

step "Post-deployment checks"
CODE="$(cast code "$PROBE")"
[[ "$CODE" != "0x" && -n "$CODE" ]] || die "no code at $PROBE"
ok "code present at $PROBE ($(( (${#CODE} - 2) / 2 )) bytes)"
expect "value read back" "$(cast call "$PROBE" 'value()(uint256)' | awk '{print $1}')" "$VALUE"
for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
  expect "value on $url" "$(cast call --rpc-url "$url" "$PROBE" 'value()(uint256)' | awk '{print $1}')" "$VALUE"
done

set_deployment '.probe' "$PROBE"
set_deployment '.transactions.deployProbe' "$(jq -r '.receipts[0].transactionHash' "$RUN")"
echo "probe recorded in $DEPLOYMENTS"
