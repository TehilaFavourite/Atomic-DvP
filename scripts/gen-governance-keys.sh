#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate the non-validator keys for the local network, as Foundry encrypted keystores.
# (Governance keys first; the application and participant keys were added in M1.)
#
# Usage: scripts/gen-governance-keys.sh
#
# Writes into network/keys/ (git-ignored):
#   genesis-owner   temporary owner of ValidatorSet, written into genesis storage. Used only
#                   to hand ownership to the timelock, then never again.
#   safe-owner-1..3 owners of the 2-of-3 governance Safe.
#   deployer        deploys contracts and pays for nothing (the network has free gas).
#   kyc-agent, token-agent, issuer, operator
#                   application roles: identity registry agent, bond agent, cash issuer and
#                   DvP operator (the key the settlement service signs with).
#   seller, buyer   demo trading participants.
#   outsider        an account that is never put on the allowlist, for negative tests.
#   <name>.address  the account address of each key, for scripts that only need the address.
#   .password       random keystore password, mode 600.
#
# These keys are separate from the validator node keys in network/nodes/. An existing
# keystore is never overwritten.
#
# The password file sits next to the keystores, so the encryption protects against an
# accidental commit or copy of a keystore file, not against someone who can read this
# directory. That is acceptable for a disposable local network only; a real deployment
# would keep these keys in separate hardware wallets or an HSM.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="$ROOT/network/keys"
NAMES=(
  genesis-owner safe-owner-1 safe-owner-2 safe-owner-3 deployer
  # Application roles and demo participants (M1 onwards).
  kyc-agent token-agent issuer operator seller buyer
  # Deliberately left off the account allowlist; used by the permissioning tests.
  outsider
)

mkdir -p "$DIR"
chmod 700 "$DIR"

if [[ ! -e "$DIR/.password" ]]; then
  (umask 077 && openssl rand -hex 32 >"$DIR/.password")
  echo "generated keystore password file"
fi
chmod 600 "$DIR/.password"

# Passed through the environment so the password never appears in a process argument list.
CAST_PASSWORD="$(<"$DIR/.password")"
export CAST_PASSWORD

for name in "${NAMES[@]}"; do
  if [[ -e "$DIR/$name" ]]; then
    echo "$name: keystore exists, not regenerating"
  else
    (umask 077 && cast wallet new "$DIR" "$name" >/dev/null)
    echo "$name: generated new key"
  fi
  chmod 600 "$DIR/$name"

  # Always re-derive the address from the keystore, so it cannot drift from the key.
  address="$(cast wallet address --keystore "$DIR/$name" --password-file "$DIR/.password" | tr 'A-F' 'a-f')"
  if ! [[ "$address" =~ ^0x[0-9a-f]{40}$ ]]; then
    echo "error: could not derive an address for $name" >&2
    exit 1
  fi
  printf '%s\n' "$address" >"$DIR/$name.address"
  chmod 644 "$DIR/$name.address"
  echo "$name: address $address"
done

# Every key must be distinct from every other key and from every validator key.
ALL="$(cat "$DIR"/*.address "$ROOT"/network/nodes/node*/address 2>/dev/null | tr 'A-F' 'a-f' | sort)"
if [[ -n "$(uniq -d <<<"$ALL")" ]]; then
  echo "error: duplicate address among governance and validator keys" >&2
  exit 1
fi
