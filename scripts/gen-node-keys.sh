#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate secp256k1 node keys for the Besu validators.
#
# Usage: scripts/gen-node-keys.sh [node-count]   (default: 4)
#
# For each node N, writes into network/nodes/nodeN/:
#   key      private key (0x + 64 hex), mode 600, git-ignored
#   key.pub  public key (0x + 128 hex); the enode ID used in static-nodes.json
#   address  account address derived from the key; the validator address in genesis
#
# An existing key is never overwritten: regenerating a validator's key changes
# its identity and invalidates genesis and static-nodes.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COUNT="${1:-4}"

if ! [[ "$COUNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: node count must be a positive integer, got '$COUNT'" >&2
  exit 1
fi

# Use the same Besu image as the network, read from compose.yaml so it is defined once.
IMAGES="$(docker compose -f "$ROOT/compose.yaml" config --images | sort -u)"
IMAGE_COUNT="$(grep -c '' <<<"$IMAGES")"
if [[ "$IMAGE_COUNT" -ne 1 ]]; then
  echo "error: expected exactly one Besu image in compose.yaml, found:" >&2
  echo "$IMAGES" >&2
  exit 1
fi
IMAGE="$IMAGES"

# Resolved once, as plain assignments, so a failure stops the script under set -e.
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

for ((n = 1; n <= COUNT; n++)); do
  dir="$ROOT/network/nodes/node$n"
  mkdir -p "$dir"

  if [[ -e "$dir/key" ]]; then
    echo "node$n: key exists, not regenerating"
  else
    # --network none: key generation needs no network access.
    # --hostname localhost: without a network, Java logging cannot resolve the
    # container's random hostname and prints a stack trace.
    # --user: files are owned by the host user, not root.
    # umask 077: the private key is created mode 600.
    # --data-path: Besu only generates a key at <data-path>/key; the
    # subcommand's --node-private-key-file option loads an existing key only.
    docker run --rm --network none --hostname localhost \
      --user "$HOST_UID:$HOST_GID" \
      -v "$dir:/out" \
      --entrypoint /bin/bash \
      "$IMAGE" \
      -c 'umask 077 && /opt/besu/bin/besu --data-path=/out public-key export --to=/out/key.pub' \
      >/dev/null
    echo "node$n: generated new key"
  fi

  # Always re-derive the public outputs from the key, so they cannot drift from it.
  docker run --rm --network none --hostname localhost \
    --user "$HOST_UID:$HOST_GID" \
    -v "$dir:/out" \
    --entrypoint /bin/bash \
    "$IMAGE" \
    -c 'umask 022 && /opt/besu/bin/besu --data-path=/out public-key export --to=/out/key.pub && /opt/besu/bin/besu --data-path=/out public-key export-address --to=/out/address' \
    >/dev/null

  chmod 600 "$dir/key"
  chmod 644 "$dir/key.pub" "$dir/address"

  if ! grep -Eq '^0x[0-9a-f]{64}$' "$dir/key"; then
    echo "error: node$n key is not 0x + 64 lowercase hex" >&2
    exit 1
  fi
  if ! grep -Eq '^0x[0-9a-f]{128}$' "$dir/key.pub"; then
    echo "error: node$n key.pub is not 0x + 128 lowercase hex" >&2
    exit 1
  fi
  if ! grep -Eq '^0x[0-9a-f]{40}$' "$dir/address"; then
    echo "error: node$n address is not 0x + 40 lowercase hex" >&2
    exit 1
  fi

  address="$(<"$dir/address")"
  echo "node$n: address $address"
done
