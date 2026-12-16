#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate network/genesis.json for the QBFT network.
#
# Usage: scripts/gen-genesis.sh
#
# The ValidatorSet contract is placed in the genesis alloc: its runtime bytecode as `code`
# and its initial state as `storage`. No constructor ever runs, so:
#   - the build is refused if the artifact has any immutable (its value would be zero);
#   - every storage slot is computed from the compiler's storage layout, never hard-coded,
#     and the build is refused if the layout is not exactly the four variables this
#     script knows how to fill.
#
# Inputs:  src/ValidatorSet.sol (compiled here), network/nodes/node{1..4}/address,
#          network/keys/genesis-owner.address, compose.yaml (chain ID).
# Output:  network/genesis.json (git-ignored; it changes whenever the bytecode does).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/network/genesis.json"

# Fixed, well-known address for the validator contract (the one Besu's docs use).
VALIDATOR_SET_ADDRESS="0x0000000000000000000000000000000000007777"
INITIAL_VALIDATORS=4

# Network constants. See docs/decisions.md.
BLOCK_PERIOD_SECONDS=2
REQUEST_TIMEOUT_SECONDS=4
EPOCH_LENGTH=30000
PER_TX_GAS_LIMIT=16777216       # EIP-7825 cap, 2^24, set explicitly
BLOCK_GAS_LIMIT=0x1c9c380       # 30,000,000
GENESIS_TIMESTAMP=0x6940a100    # 2025-12-16T00:00:00Z, fixed so genesis is reproducible
# RLP([32 zero bytes of vanity, no validators, no vote, round 0, no seals]): with contract
# validator selection the validators live in contract storage, not in extraData.
EXTRA_DATA="0xe5a00000000000000000000000000000000000000000000000000000000000000000c0c080c0"
# "critical byzantine fault tolerance" in ASCII: marks the chain as IBFT2/QBFT.
MIX_HASH="0x63746963616c2062797a616e74696e65206661756c7420746f6c6572616e6365"

die() {
  echo "error: $*" >&2
  exit 1
}

read_address() {
  local file="$1" value
  [[ -f "$file" ]] || die "$file missing"
  value="$(tr 'A-F' 'a-f' <"$file" | tr -d '[:space:]')"
  [[ "$value" =~ ^0x[0-9a-f]{40}$ ]] || die "$file is not an address"
  [[ "$value" != "0x0000000000000000000000000000000000000000" ]] || die "$file is the zero address"
  printf '%s' "$value"
}

# 32-byte, 0x-prefixed, zero-padded hex word from a number or an address.
word() {
  cast to-uint256 "$1"
}

# --- inputs ------------------------------------------------------------------------------

CHAIN_ID="$(docker compose -f "$ROOT/compose.yaml" config --format json \
  | jq -r '[.services[].environment.BESU_NETWORK_ID] | unique | if length == 1 then .[0] else error("nodes disagree on BESU_NETWORK_ID") end')"
[[ "$CHAIN_ID" =~ ^[1-9][0-9]*$ ]] || die "could not read the chain ID from compose.yaml"

OWNER="$(read_address "$ROOT/network/keys/genesis-owner.address")"

validators=()
for ((n = 1; n <= INITIAL_VALIDATORS; n++)); do
  validators+=("$(read_address "$ROOT/network/nodes/node$n/address")")
done
if [[ "$(printf '%s\n' "${validators[@]}" | sort -u | wc -l | tr -d ' ')" -ne "$INITIAL_VALIDATORS" ]]; then
  die "validator addresses are not all different"
fi
for v in "${validators[@]}"; do
  [[ "$v" != "$OWNER" ]] || die "the genesis owner must not be a validator key"
done

# --- compile and check the artifact ----------------------------------------------------------

(cd "$ROOT" && forge build --silent src/ValidatorSet.sol)
ARTIFACT="$ROOT/out/ValidatorSet.sol/ValidatorSet.json"
[[ -f "$ARTIFACT" ]] || die "$ARTIFACT missing after build"

IMMUTABLES="$(jq '.deployedBytecode.immutableReferences // {} | length' "$ARTIFACT")"
[[ "$IMMUTABLES" -eq 0 ]] || die "ValidatorSet has $IMMUTABLES immutable(s); genesis cannot initialise them"

LINKS="$(jq '.deployedBytecode.linkReferences // {} | length' "$ARTIFACT")"
[[ "$LINKS" -eq 0 ]] || die "ValidatorSet has unlinked library references"

CODE="$(jq -r '.deployedBytecode.object' "$ARTIFACT")"
[[ "$CODE" =~ ^0x([0-9a-f]{2})+$ ]] || die "runtime bytecode is empty or not hex"

# The layout must be exactly these variables, each starting at offset 0 of its own slot.
EXPECTED_LABELS='["_indexPlusOne","_validators","owner","pendingOwner"]'
ACTUAL_LABELS="$(jq -c '[.storageLayout.storage[].label] | sort' "$ARTIFACT")"
[[ "$ACTUAL_LABELS" == "$EXPECTED_LABELS" ]] \
  || die "unexpected storage layout $ACTUAL_LABELS; update this script before generating genesis"

slot_of() {
  local label="$1" type_prefix="$2" entry
  entry="$(jq -c --arg l "$label" '.storageLayout.storage[] | select(.label == $l)' "$ARTIFACT")"
  [[ "$(jq -r '.offset' <<<"$entry")" == "0" ]] || die "$label does not start at offset 0"
  [[ "$(jq -r '.type' <<<"$entry")" == "$type_prefix"* ]] \
    || die "$label has type $(jq -r '.type' <<<"$entry"), expected $type_prefix…"
  jq -r '.slot' <<<"$entry"
}

OWNER_SLOT="$(slot_of owner t_address)"
slot_of pendingOwner t_address >/dev/null   # checked, left zero: no transfer in progress
VALIDATORS_SLOT="$(slot_of _validators t_array)"
INDEX_SLOT="$(slot_of _indexPlusOne t_mapping)"

# --- storage -----------------------------------------------------------------------------

STORAGE="$(jq -n '{}')"
put() {
  STORAGE="$(jq --arg k "$1" --arg v "$2" '. + {($k): $v}' <<<"$STORAGE")"
}

put "$(word "$OWNER_SLOT")" "$(word "$OWNER")"
# A dynamic array stores its length in its own slot and element i at keccak256(slot) + i.
put "$(word "$VALIDATORS_SLOT")" "$(word "$INITIAL_VALIDATORS")"
ARRAY_BASE="$(cast keccak "$(word "$VALIDATORS_SLOT")")"
for ((i = 0; i < INITIAL_VALIDATORS; i++)); do
  v="${validators[$i]}"
  element_slot="$(cast to-uint256 "$(cast --to-dec "$ARRAY_BASE" | python3 -c "import sys; print(int(sys.stdin.read()) + $i)")")"
  put "$element_slot" "$(word "$v")"
  # A mapping stores the value for key k at keccak256(abi.encode(k, slot)).
  put "$(cast index address "$v" "$INDEX_SLOT")" "$(word "$((i + 1))")"
done

# --- genesis -----------------------------------------------------------------------------

TMP="$(mktemp "$OUT.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

jq -n \
  --argjson chainId "$CHAIN_ID" \
  --argjson period "$BLOCK_PERIOD_SECONDS" \
  --argjson timeout "$REQUEST_TIMEOUT_SECONDS" \
  --argjson epoch "$EPOCH_LENGTH" \
  --argjson perTx "$PER_TX_GAS_LIMIT" \
  --arg contract "$VALIDATOR_SET_ADDRESS" \
  --arg gasLimit "$BLOCK_GAS_LIMIT" \
  --arg timestamp "$GENESIS_TIMESTAMP" \
  --arg extraData "$EXTRA_DATA" \
  --arg mixHash "$MIX_HASH" \
  --arg code "$CODE" \
  --argjson storage "$STORAGE" \
  '{
    config: {
      chainId: $chainId,
      berlinBlock: 0,
      londonBlock: 0,
      shanghaiTime: 0,
      cancunTime: 0,
      pragueTime: 0,
      osakaTime: 0,
      zeroBaseFee: true,
      qbft: {
        blockperiodseconds: $period,
        epochlength: $epoch,
        requesttimeoutseconds: $timeout,
        pertxgaslimit: $perTx,
        validatorcontractaddress: $contract
      }
    },
    nonce: "0x0",
    timestamp: $timestamp,
    gasLimit: $gasLimit,
    difficulty: "0x1",
    mixHash: $mixHash,
    coinbase: "0x0000000000000000000000000000000000000000",
    extraData: $extraData,
    alloc: {
      ($contract): {
        comment: "ValidatorSet: runtime bytecode and initial storage generated by scripts/gen-genesis.sh",
        balance: "0x0",
        code: $code,
        storage: $storage
      }
    }
  }' >"$TMP"

# Validate, then overwrite in place (not rename). A rename gives the file a new inode, and a
# container started straight afterwards can miss it through Docker Desktop/OrbStack file
# sharing ("genesis.json: No such file or directory").
jq -e '.alloc | length == 1' "$TMP" >/dev/null || die "generated genesis is not valid JSON"
cat "$TMP" >"$OUT"
chmod 644 "$OUT"
rm -f "$TMP"
trap - EXIT

echo "wrote $OUT"
echo "  chain ID        $CHAIN_ID"
echo "  validator set   $VALIDATOR_SET_ADDRESS (${#CODE} hex chars of code, $(jq 'length' <<<"$STORAGE") storage slots)"
echo "  genesis owner   $OWNER"
printf '  validator       %s\n' "${validators[@]}"
