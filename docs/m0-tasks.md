# M0 task list

Design rationale for each item is in [decisions.md](decisions.md).

## Keys and configuration

- [x] Generate governance keys (3 Safe owners) separately from validator node keys; governance keys never run a validator node.
- [x] Store the deployer key in a Foundry encrypted keystore; never put a raw private key in configuration.
- [x] Read the RPC URL and the timelock minimum delay from per-network configuration (local delay: 60s).

## Network

- [x] Docker Compose with four Besu validators sharing the pinned `hyperledger/besu:26.11.0@sha256:3d6ac036…8808` image.
- [x] Generate four node keys (`network/nodes/nodeN/key`, git-ignored) with `scripts/gen-node-keys.sh`.
- [x] Generate `network/static-nodes.json` from the nodes' public keys and Compose IPs with `scripts/gen-static-nodes.sh`.
- [x] First-start checks: discovery off, `net_version` = chain ID, sync mode FULL, keys copied into tmpfs and readable only by `besu`, all four nodes healthy and producing blocks.
- [x] Genesis: Osaka active, QBFT contract-based validator selection, validator contract address and initial four-validator set in genesis storage, `pertxgaslimit` = `16777216`.
- [x] Foundry project: Solidity `0.8.38`, `evm_version = "osaka"`, optimizer on (200 runs), storage layout in artifacts.
- [x] Genesis storage generator: build, read the validator contract's storage layout, write `alloc` code and storage; fail if the artifact has any immutable references.

## Contracts and deployment

- [x] Validator contract (option A): owner-controlled add/remove with 4–32 bounds, two-step ownership, no renounce, events, not upgradeable.
- [x] Foundry deployment script (broadcast) for the test contract.
- [x] Post-deployment checks: deployed address has code; read back a known value.
- [x] Write deployed addresses and chain metadata to a per-network JSON file for M5.
- [x] Deploy official Safe v1.5.0 singleton and proxy factory from Safe's published compiled artifacts (never compiled by this project); verify runtime code against `safe-deployments` hashes; create a 2-of-3 Safe; read back singleton, owners, threshold; record addresses and tx hashes.
- [x] Deploy `TimelockController`: Safe as sole proposer and canceller, `EXECUTOR_ROLE` granted to the zero address, timelock as its own admin; setup admin renounces.
- [x] Generate the temporary genesis owner as a fresh key used for nothing else (not a validator, Safe owner or deployer key); its address goes into genesis storage as the validator contract's `owner`.
- [x] Straight after the network starts, before any other deployment: deploy the Safe and timelock, have the temporary genesis owner call `transferOwnership(timelock)`, then accept through a Safe-scheduled timelock operation. Verify `owner == timelock` and `pendingOwner == 0`; the temporary genesis owner then loses all authority.

## Executor scope

- [x] Any account can execute a ready operation in M0. Once M1 account permissioning is on, only permitted accounts can submit the execution transaction; record this as an M1 test.

## Tests

- [x] 2-of-3 Safe threshold (one signature is insufficient).
- [x] Temporary genesis owner loses control: its validator-contract calls revert after the transfer.
- [x] Four-validator floor and 32-validator cap.
- [x] Key rotation at exactly 4 validators: add-then-remove in one timelock batch succeeds; remove-first reverts.
- [x] Key rotation at exactly 32 validators: remove-then-add in one timelock batch succeeds; add-first reverts.
- [x] Batch atomicity, integration test with the real OpenZeppelin `TimelockController` owning `ValidatorSet`: `scheduleBatch` an add plus a remove where one call reverts, wait out the delay, and show `executeBatch` reverts with neither change applied (validator set byte-for-byte unchanged) and the operation still `Ready`, not `Done`. The `ValidatorSet` unit tests make the two calls separately, so they do not prove atomicity.
- [x] Validator contract invariants: length always 4–32; no duplicates or zero addresses; `indexPlusOne` agrees with the array; `getValidators()` never reverts; only the owner changes state.
- [x] Minimum delay enforced; delay changes go through the timelock and wait out the current delay.
- [x] Executing before the operation is ready reverts.
- [x] Executing with altered calldata reverts (different, unscheduled operation ID).
- [x] Execution by an approved account succeeds.
- [x] Predecessor ordering: a dependent operation cannot execute before its predecessor.
- [x] Cancellation: a cancelled operation cannot execute; it returns to `Unset` and can be rescheduled with the same ID, which must wait a full new delay.
- [x] An executed (`Done`) operation ID can never be scheduled again.
- [x] Foundry EVM target is not newer than the genesis fork.
- [x] Largest M0 deployments fit under the per-transaction gas cap.

## Integration run

- [x] Start the 5th Besu node and confirm it is fully synced **before** the add-validator operation executes.
  - Node5 joins without restarting nodes 1–4 (checked in Besu 26.11.0 source). Nodes 1–4 read `static-nodes.json` only at startup and have `ADMIN` disabled, but neither is needed: node5 lists nodes 1–4 in its own static-nodes file and dials them, and each of nodes 1–4 accepts the inbound connection. `RlpxAgent.handleIncomingConnection` requires only that the local node is ready and the peer is permitted (our `--net-restrict` subnet; no node permissioning in M0). `EthPeers.gatePeerConnection` then requires a matching fork ID (same genesis), no existing connection, and fewer than `--max-peers` (default 25) peers. Nothing requires the peer to appear in the receiving node's static-nodes file.
  - Consequences: node5 needs an IP inside `172.30.10.0/24` and the same genesis file. Only node5 redials after a dropped connection, because nodes 1–4 do not list it as static. After M1 node permissioning, node5 must be on the node allowlist before it can connect.
- [x] Schedule, wait, and execute adding the 5th validator; verify blocks continue.
- [x] Schedule, wait, and execute removing it; verify blocks continue.

## Documentation

- [x] `UPGRADING.md`: rolling, one-validator-at-a-time Besu upgrade procedure (exercised in M6). The image is defined once in `compose.yaml`, so the procedure needs a per-node image override. After any image change, check that `/opt/besu/bin/besu-entry.sh` still exists in the new image, because our Compose entrypoint calls it directly.
