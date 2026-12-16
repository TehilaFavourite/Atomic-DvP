# Upgrading Besu, one validator at a time

The network has four QBFT validators and needs three to produce blocks (n = 3f + 1, f = 1). One validator can therefore be offline at any time without stopping the chain. A rolling upgrade uses that: upgrade one node, confirm it is back and blocks are flowing, then move to the next. Two validators down at once halts the chain, so never start on the next node early.

`compose.yaml` defines the Besu image once, in the shared `x-besu-node` block. Changing it there and running `docker compose up -d` would recreate all four nodes together and halt the chain. The rolling procedure uses a temporary per-node override file instead.

## Before you start

1. Read the Besu release notes for every version between the current and the target one. Look for breaking changes, database migrations and changes to defaults (sync mode, discovery, the per-transaction gas cap, storage format).
2. Pin the new image by tag **and** digest, the same way `compose.yaml` does:
   ```sh
   docker buildx imagetools inspect hyperledger/besu:<new-tag>   # copy the index digest
   NEW_IMAGE='hyperledger/besu:<new-tag>@sha256:<digest>'
   ```
3. Check the new image still has the entry script our Compose entrypoint calls directly:
   ```sh
   docker run --rm --entrypoint /bin/bash "$NEW_IMAGE" -c 'ls -l /opt/besu/bin/besu-entry.sh'
   ```
   If it is missing or has moved, update the `entrypoint` in `compose.yaml` first.
4. Confirm the network is healthy: `scripts/check-network.sh` must pass, with all four validators up.
5. If the release activates a new fork, that is a different, coordinated change: every node must run a version that knows the fork before the fork's activation time. Do the rolling upgrade first with the fork still inactive, then schedule the fork.

## Upgrade one node

Repeat for `node4`, `node3`, `node2`, then `node1` (node1 last: it is the RPC endpoint the scripts use).

1. Add the node to the override file, `compose.upgrade.yaml` (create it for the first node):
   ```yaml
   services:
     node4:
       image: hyperledger/besu:<new-tag>@sha256:<digest>
   ```
2. Recreate only that node. `--no-deps` and the service name keep Compose away from the others:
   ```sh
   docker compose -f compose.yaml -f compose.upgrade.yaml up -d --no-deps node4
   ```
   The node keeps its data volume and its key, so it restarts with the same identity and chain data.
3. While it is down, the other three keep producing blocks. Check from another node:
   ```sh
   cast block-number --rpc-url http://127.0.0.1:8545
   ```
4. Wait for the upgraded node to come back, then verify **all** of these before touching the next node:
   - it reports the new version: `cast rpc --rpc-url http://127.0.0.1:8548 web3_clientVersion`
   - it is healthy: `docker compose -f compose.yaml -f compose.upgrade.yaml ps node4`
   - it has three peers: `cast rpc --rpc-url http://127.0.0.1:8548 net_peerCount` returns `0x3`
   - it has caught up: its `eth_blockNumber` is within one block of node1's
   - it is signing again: within a few blocks, a block's `miner` is this node's address (`cast block <n> --field miner`)
   - the chain is advancing on all four nodes

If a check fails, stop. Three validators are still enough to run the chain. Roll the node back by removing its entry from `compose.upgrade.yaml` and running the same `up -d --no-deps <node>` command. A rollback only works if the new version has not migrated the database in a way the old version cannot read, which is why step 1 of "Before you start" matters.

## Finish

1. When all four nodes run the new image, change the image in `compose.yaml` (the `x-besu-node` block) to the new tag and digest, and delete `compose.upgrade.yaml`.
2. Run `docker compose up -d`. Compose should report every container as up to date and recreate nothing. If it wants to recreate nodes, the image string in `compose.yaml` does not match the override exactly: fix it before continuing.
3. Run `scripts/check-network.sh`.
4. Record the change in `docs/decisions.md` ("Besu image pinning").

## What this procedure does not cover

- **Validator set changes** go through the Safe and timelock, not through upgrades. See `scripts/integration-validator5.sh`.
- **Changes to `genesis.json`** (other than adding a future fork or transition) create a different chain. The local network is wiped and restarted (`docker compose down -v`, `scripts/gen-genesis.sh`, `docker compose up -d`, `scripts/deploy-governance.sh`).
- **Upgrading the validator contract.** It is deliberately not upgradeable. If it ever became unusable, recovery is Besu's genesis `transitions` override of the validator set at a future block, applied by every operator.

The single-validator stop and restart that this procedure relies on is exercised by the M6 fault scripts.
