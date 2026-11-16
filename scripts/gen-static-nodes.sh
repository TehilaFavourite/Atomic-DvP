#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate network/static-nodes.json from the validators' public keys.
#
# Usage: scripts/gen-static-nodes.sh
#
# Each entry is enode://<public key without 0x>@<fixed IP>:<P2P port>.
# Node names, IPs and the P2P port are read from compose.yaml, and public keys
# from network/nodes/<node>/key.pub, so this file cannot drift from either.
# Every node mounts the same file; Besu skips its own entry.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/network/static-nodes.json"

# One line per node: "<service> <ipv4_address> <BESU_P2P_PORT>", sorted by service name.
NODES="$(docker compose -f "$ROOT/compose.yaml" config --format json \
  | jq -r '.services | to_entries[]
      | select(.key | test("^node[0-9]+$"))
      | [.key, .value.networks.besu.ipv4_address, .value.environment.BESU_P2P_PORT]
      | @tsv' \
  | sort -V)"

if [[ -z "$NODES" ]]; then
  echo "error: no nodeN services found in compose.yaml" >&2
  exit 1
fi

enodes=()
while IFS=$'\t' read -r name ip port; do
  if ! [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: $name has no fixed IPv4 address on the besu network" >&2
    exit 1
  fi
  if ! [[ "$port" =~ ^[0-9]+$ ]]; then
    echo "error: $name has no BESU_P2P_PORT" >&2
    exit 1
  fi

  pubfile="$ROOT/network/nodes/$name/key.pub"
  if [[ ! -f "$pubfile" ]]; then
    echo "error: $pubfile missing; run scripts/gen-node-keys.sh first" >&2
    exit 1
  fi
  pub="$(<"$pubfile")"
  if ! [[ "$pub" =~ ^0x[0-9a-f]{128}$ ]]; then
    echo "error: $pubfile is not 0x + 128 lowercase hex" >&2
    exit 1
  fi

  enodes+=("enode://${pub#0x}@$ip:$port")
done <<<"$NODES"

# Write to a temporary file, then move it into place, so a failure never
# leaves a half-written static-nodes.json behind.
TMP="$(mktemp "$OUT.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
printf '%s\n' "${enodes[@]}" | jq -R . | jq -s . >"$TMP"
chmod 644 "$TMP"
mv "$TMP" "$OUT"
trap - EXIT

echo "wrote $OUT (${#enodes[@]} nodes)"
