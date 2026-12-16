#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# M1 tests: node and account permissioning on the live network.
#
# Usage: scripts/test-permissioning.sh
#
# Account permissioning
#   1. An allowlisted account can send a transaction.
#   2. An account that is not on the allowlist is refused by every node.
#   3. The same refusal covers executing a timelock operation: with permissioning on, the
#      "open executor" role means "any allowlisted account", not "anyone".
# Node permissioning
#   4. A node with an unknown key, on the right subnet with the right genesis and
#      static-nodes file, cannot peer and stays at block 0.
#   5. Control: node5, which is on the allowlist, peers with all four validators.
# EIP-7702
#   6. An account that is not on the allowlist signs an EIP-7702 authorization; an
#      allowlisted account sponsors it. The unlisted account then has delegated code and
#      contracts see it as msg.sender. This documents a limit of account permissioning:
#      it restricts who may SEND a transaction, not which accounts may ACT.
set -euo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

DEPLOYER="$(key_address deployer)"
OUTSIDER="$(key_address outsider)"
NOT_AUTHORIZED="Sender account not authorized to send transactions"
IMAGE="$(docker compose -f "$ROOT/compose.yaml" config --images | sort -u)"

# send_expect_refused <rpc url> <key> <to> [signature args...]
send_expect_refused() {
  local url="$1" key="$2" out
  shift 2
  if out="$(cast send --rpc-url "$url" --keystore "$KEYS/$key" --password-file "$KEYS/.password" \
    --legacy --gas-price 0 --gas-limit 200000 "$@" 2>&1)"; then
    die "transaction from $key was accepted by $url"
  fi
  grep -q "$NOT_AUTHORIZED" <<<"$out" || die "unexpected error from $url: $out"
}

step "1. An allowlisted account can send a transaction"
send_as deployer "$DEPLOYER" --value 0 >/dev/null
ok "deployer's transaction was mined"

step "2. An account that is not on the allowlist is refused by every node"
grep -qi "${OUTSIDER#0x}" "$ROOT/network/permissions_config.toml" && die "outsider is on the allowlist"
for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
  send_expect_refused "$url" outsider "$OUTSIDER" --value 0
  ok "$url refused the outsider: $NOT_AUTHORIZED"
done

step "3. The timelock's open executor role is limited to allowlisted accounts"
TIMELOCK="$(get_deployment '.timelock')"
[[ -n "$TIMELOCK" ]] || die "governance is not deployed; run scripts/deploy-governance.sh"
send_expect_refused "$RPC_URL" outsider "$TIMELOCK" 'execute(address,uint256,bytes,bytes32,bytes32)' \
  "$VALIDATOR_SET" 0 "$(cast calldata 'acceptOwnership()')" "$ZERO_BYTES32" "$ZERO_BYTES32"
ok "the outsider cannot submit timelock.execute"

step "4. A node that is not on the allowlist cannot peer"
INTRUDER_DIR="$ROOT/network/nodes/intruder"
INTRUDER_RPC="http://127.0.0.1:8559"
mkdir -p "$INTRUDER_DIR"
if [[ ! -e "$INTRUDER_DIR/key" ]]; then
  docker run --rm --network none --hostname localhost --user "$(id -u):$(id -g)" \
    -v "$INTRUDER_DIR:/out" --entrypoint /bin/bash "$IMAGE" \
    -c 'umask 077 && /opt/besu/bin/besu --data-path=/out public-key export --to=/out/key.pub' >/dev/null
  rm -rf "$INTRUDER_DIR"/{caches,database,DATABASE_METADATA.json,VERSION_METADATA.json} 2>/dev/null || true
fi
INTRUDER_PUB="$(<"$INTRUDER_DIR/key.pub")"
grep -q "${INTRUDER_PUB#0x}" "$ROOT/network/permissions_config.toml" && die "intruder is on the allowlist"

docker rm -f atomic-dvp-intruder >/dev/null 2>&1 || true
# Same image, subnet, genesis and static-nodes file as a real validator. It runs without
# permissioning of its own (an attacker controls their own node), so it dials all four
# validators; they must refuse it.
docker run -d --name atomic-dvp-intruder --network atomic-dvp_besu --ip 172.30.10.66 \
  -p 127.0.0.1:8559:8545 --user root --entrypoint /bin/bash \
  -v "$ROOT/network/genesis.json:/opt/besu/config/genesis.json:ro" \
  -v "$ROOT/network/static-nodes.json:/opt/besu/config/static-nodes.json:ro" \
  -v "$INTRUDER_DIR/key:/run/besu-secrets/key:ro" \
  -e BESU_GENESIS_FILE=/opt/besu/config/genesis.json -e BESU_NETWORK_ID="$CHAIN_ID" \
  -e BESU_DATA_PATH=/tmp/besu-data -e BESU_SYNC_MODE=FULL \
  -e BESU_NODE_PRIVATE_KEY_FILE=/tmp/key -e BESU_DISCOVERY_ENABLED=false \
  -e BESU_STATIC_NODES_FILE=/opt/besu/config/static-nodes.json \
  -e BESU_P2P_HOST=172.30.10.66 -e BESU_P2P_PORT=30303 \
  -e BESU_RPC_HTTP_ENABLED=true -e BESU_RPC_HTTP_HOST=0.0.0.0 -e BESU_RPC_HTTP_API=ETH,NET \
  -e BESU_HOST_ALLOWLIST=localhost,127.0.0.1 -e BESU_MIN_GAS_PRICE=0 \
  "$IMAGE" -c 'install -m 0400 /run/besu-secrets/key /tmp/key && exec /opt/besu/bin/besu' >/dev/null
trap 'docker rm -f atomic-dvp-intruder >/dev/null 2>&1 || true' EXIT

for _ in $(seq 1 40); do
  cast block-number --rpc-url "$INTRUDER_RPC" >/dev/null 2>&1 && break
  sleep 2
done
cast block-number --rpc-url "$INTRUDER_RPC" >/dev/null 2>&1 || die "the intruder node did not start"
echo "      intruder is up; giving it 45s to try to peer…"
sleep 45
expect "intruder peer count" "$(cast to-dec "$(cast rpc --rpc-url "$INTRUDER_RPC" net_peerCount | tr -d '"')")" "0"
expect "intruder block number" "$(cast block-number --rpc-url "$INTRUDER_RPC")" "0"
[[ "$(cast block-number)" -gt 0 ]] || die "the real chain is not ahead of block 0, so the check above proves nothing"
for url in $(jq -r '.nodeRpcUrls[]' "$CONFIG"); do
  expect "$url peer count is still 3" "$(cast to-dec "$(cast rpc --rpc-url "$url" net_peerCount | tr -d '"')")" "3"
done
docker rm -f atomic-dvp-intruder >/dev/null
trap - EXIT

step "5. Control: node5, which is on the allowlist, does peer"
COMPOSE5=(docker compose -f "$ROOT/compose.yaml" --profile node5)
"${COMPOSE5[@]}" up -d node5 >/dev/null 2>&1
PEERS=0
for _ in $(seq 1 60); do
  PEERS="$(cast to-dec "$(cast rpc --rpc-url http://127.0.0.1:8549 net_peerCount 2>/dev/null | tr -d '"')" 2>/dev/null || echo 0)"
  [[ "$PEERS" == "4" ]] && break
  sleep 3
done
expect "node5 peer count" "$PEERS" "4"
[[ "$(cast block-number --rpc-url http://127.0.0.1:8549)" -gt 0 ]] || die "node5 did not sync"
ok "node5 is importing blocks (at block $(cast block-number --rpc-url http://127.0.0.1:8549))"
"${COMPOSE5[@]}" stop node5 >/dev/null 2>&1
"${COMPOSE5[@]}" rm -f node5 >/dev/null 2>&1

step "6. EIP-7702: an unlisted account can act through an allowlisted sponsor"
deploy() {
  forge create --root "$ROOT" --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
    --legacy --gas-price 0 --broadcast --json "$1" | jq -r '.deployedTo'
}
RECORDER="$(deploy script/permissioning/Eip7702Demo.sol:SenderRecorder)"
RELAY="$(deploy script/permissioning/Eip7702Demo.sol:OpenRelay)"
send_as deployer "$RECORDER" 'poke()' >/dev/null
expect "recorder starts with the deployer as last sender" "$(cast call "$RECORDER" 'lastSender()(address)')" \
  "$(cast to-check-sum-address "$DEPLOYER")"

# The outsider signs an authorization off-chain; it never sends a transaction.
OUTSIDER_NONCE_BEFORE="$(cast nonce "$OUTSIDER")"
AUTH="$(cast wallet sign-auth "$RELAY" --keystore "$KEYS/outsider" --password-file "$KEYS/.password" --rpc-url "$RPC_URL")"
send_expect_refused "$RPC_URL" outsider "$RECORDER" 'poke()'
ok "the outsider still cannot send a transaction itself"

# An allowlisted account sponsors a type-4 transaction carrying that authorization.
# (cast asks for confirmation before sending an authorization; answer it.)
SPONSORED="$(echo y | cast send --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --gas-price 0 --priority-gas-price 0 --auth "$AUTH" "$DEPLOYER" --value 0 --json 2>/dev/null | grep -o '{.*')"
expect "sponsored transaction type" "$(jq -r '.type' <<<"$SPONSORED")" "0x4"
expect "sponsored transaction status" "$(jq -r '.status' <<<"$SPONSORED")" "0x1"
expect "outsider account now has delegated code" "$(lower "$(cast code "$OUTSIDER")")" "0xef0100$(lower "${RELAY#0x}")"
expect "outsider nonce advanced without it sending anything" "$(cast nonce "$OUTSIDER")" "$((OUTSIDER_NONCE_BEFORE + 1))"

# The sponsor calls the outsider's address; the relay code runs as the outsider.
send_as deployer "$OUTSIDER" 'run(address,bytes)' "$RECORDER" "$(cast calldata 'poke()')" >/dev/null
expect "FINDING: a contract sees the unlisted account as msg.sender" \
  "$(cast call "$RECORDER" 'lastSender()(address)')" "$(cast to-check-sum-address "$OUTSIDER")"
echo "      Account permissioning limits who may send transactions. It does not stop an"
echo "      unlisted account acting on-chain when an allowlisted account sponsors it."

# Clean up: the outsider revokes the delegation (authorization to the zero address).
AUTH="$(cast wallet sign-auth "$ZERO_ADDRESS" --keystore "$KEYS/outsider" --password-file "$KEYS/.password" --rpc-url "$RPC_URL")"
echo y | cast send --rpc-url "$RPC_URL" --keystore "$KEYS/deployer" --password-file "$KEYS/.password" \
  --gas-price 0 --priority-gas-price 0 --auth "$AUTH" "$DEPLOYER" --value 0 --json >/dev/null 2>&1
expect "delegation revoked" "$(cast code "$OUTSIDER")" "0x"

echo
echo "all permissioning tests passed"
