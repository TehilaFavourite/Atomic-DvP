#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Download the official Safe v1.5.0 compiled artifacts and deployment metadata, and verify them.
#
# Usage: scripts/fetch-safe-artifacts.sh
#
# Safe is never compiled by this project: a different compiler version or settings would
# produce different bytecode, which could not match the published code hashes. Instead:
#   1. download the two npm packages Safe publishes, pinned by version;
#   2. check each tarball against the sha512 integrity value pinned below;
#   3. check that the runtime bytecode in the compiled artifact hashes to the `codeHash`
#      that safe-deployments lists for the canonical v1.5.0 deployment.
# Output: network/safe-artifacts/{Safe,SafeProxyFactory}.json (git-ignored cache) and
#         network/safe-artifacts/code-hashes.json.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/network/safe-artifacts"

ACCOUNT_URL="https://registry.npmjs.org/@safe-global/safe-smart-account/-/safe-smart-account-1.5.0.tgz"
ACCOUNT_SHA512="VIMWxoeY/kNuZVsQVvAeOFKcQS3eojCXg0ecGnesBSLn5ypYshmBhVEEU5XiurJJGTs/MrcoLTbTxhs9W9GvdQ=="
DEPLOYMENTS_URL="https://registry.npmjs.org/@safe-global/safe-deployments/-/safe-deployments-1.37.68.tgz"
DEPLOYMENTS_SHA512="K6NgZzUX+DULEpZ1ScEWemRSpP9ixpg8GBXfuGc4o64qMGUYPJKkcl8N/IXKt1t14mLAr1yofxIReVHfiywRSQ=="

die() {
  echo "error: $*" >&2
  exit 1
}

if [[ -f "$OUT/code-hashes.json" && -f "$OUT/Safe.json" && -f "$OUT/SafeProxyFactory.json" ]]; then
  echo "Safe artifacts already fetched and verified in $OUT"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fetch() {
  local url="$1" want="$2" file="$3" got
  curl -sSfL --max-time 120 -o "$file" "$url" || die "download failed: $url"
  got="$(openssl dgst -sha512 -binary "$file" | base64 | tr -d '\n')"
  [[ "$got" == "$want" ]] || die "integrity mismatch for $url: got sha512-$got"
  echo "ok    $(basename "$file") matches its pinned sha512"
}

fetch "$ACCOUNT_URL" "$ACCOUNT_SHA512" "$WORK/account.tgz"
fetch "$DEPLOYMENTS_URL" "$DEPLOYMENTS_SHA512" "$WORK/deployments.tgz"
mkdir "$WORK/account" "$WORK/deployments"
# Extract only the files needed, by exact path.
tar -xzf "$WORK/account.tgz" -C "$WORK/account" \
  package/build/artifacts/contracts/Safe.sol/Safe.json \
  package/build/artifacts/contracts/proxies/SafeProxyFactory.sol/SafeProxyFactory.json
tar -xzf "$WORK/deployments.tgz" -C "$WORK/deployments" \
  package/dist/assets/v1.5.0/safe.json \
  package/dist/assets/v1.5.0/safe_proxy_factory.json

verify() {
  local name="$1" artifact="$2" metadata="$3" got want
  [[ "$(jq -r '.version' "$metadata")" == "1.5.0" ]] || die "$name metadata is not v1.5.0"
  [[ "$(jq -r '.released' "$metadata")" == "true" ]] || die "$name v1.5.0 is not marked released"
  [[ "$(jq '(.linkReferences | length) + (.deployedLinkReferences | length)' "$artifact")" == "0" ]] \
    || die "$name artifact has unlinked libraries"
  got="$(cast keccak "$(jq -r '.deployedBytecode' "$artifact")")"
  want="$(jq -r '.deployments.canonical.codeHash' "$metadata")"
  [[ "$got" == "$want" ]] || die "$name runtime code hash $got does not match published $want"
  echo "ok    $name runtime bytecode matches the published code hash $want"
}

SAFE_ARTIFACT="$WORK/account/package/build/artifacts/contracts/Safe.sol/Safe.json"
FACTORY_ARTIFACT="$WORK/account/package/build/artifacts/contracts/proxies/SafeProxyFactory.sol/SafeProxyFactory.json"
SAFE_META="$WORK/deployments/package/dist/assets/v1.5.0/safe.json"
FACTORY_META="$WORK/deployments/package/dist/assets/v1.5.0/safe_proxy_factory.json"
verify Safe "$SAFE_ARTIFACT" "$SAFE_META"
verify SafeProxyFactory "$FACTORY_ARTIFACT" "$FACTORY_META"

mkdir -p "$OUT"
cp "$SAFE_ARTIFACT" "$OUT/Safe.json"
cp "$FACTORY_ARTIFACT" "$OUT/SafeProxyFactory.json"
jq -n \
  --arg safe "$(jq -r '.deployments.canonical.codeHash' "$SAFE_META")" \
  --arg factory "$(jq -r '.deployments.canonical.codeHash' "$FACTORY_META")" \
  --arg account "@safe-global/safe-smart-account@1.5.0 sha512-$ACCOUNT_SHA512" \
  --arg deployments "@safe-global/safe-deployments@1.37.68 sha512-$DEPLOYMENTS_SHA512" \
  '{release: "v1.5.0", sources: {artifacts: $account, metadata: $deployments},
    codeHash: {Safe: $safe, SafeProxyFactory: $factory}}' >"$OUT/code-hashes.json"
echo "wrote $OUT"
