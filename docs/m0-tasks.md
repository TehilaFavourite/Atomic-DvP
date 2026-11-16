# M0 task list

Design rationale for each item is in [decisions.md](decisions.md).

## Keys and configuration

- [ ] Generate governance keys (3 Safe owners) separately from validator node keys; governance keys never run a validator node.
- [ ] Store the deployer key in a Foundry encrypted keystore; never put a raw private key in configuration.
- [ ] Read the RPC URL and the timelock minimum delay from per-network configuration (local delay: 60s).

## Network

- [x] Docker Compose with four Besu validators sharing the pinned `hyperledger/besu:26.11.0@sha256:3d6ac036…8808` image.
- [x] Generate four node keys (`network/nodes/nodeN/key`, git-ignored) with `scripts/gen-node-keys.sh`.
- [x] Generate `network/static-nodes.json` from the nodes' public keys and Compose IPs with `scripts/gen-static-nodes.sh`.
- [ ] First-start checks: discovery off, `net_version` = chain ID, sync mode FULL, keys copied into tmpfs and readable only by `besu`, all four nodes healthy and producing blocks.
- [ ] Genesis: Osaka active, QBFT contract-based validator selection, validator contract address and initial four-validator set in genesis storage, `pertxgaslimit` = `16777216`.
- [x] Foundry project: Solidity `0.8.38`, `evm_version = "osaka"`, optimizer on (200 runs), storage layout in artifacts.
- [ ] Genesis storage generator: build, read the validator contract's storage layout, write `alloc` code and storage; fail if the artifact has any immutable references.

## Contracts and deployment

- [ ] Validator contract: owner-controlled add/remove, rejects removals that would leave fewer than four validators.
- [ ] Foundry deployment script (broadcast) for the test contract.
- [ ] Post-deployment checks: deployed address has code; read back a known value.
- [ ] Write deployed addresses and chain metadata to a per-network JSON file for M5.
- [ ] Deploy official Safe v1.5.0 singleton and proxy factory from Safe's published compiled artifacts (never compiled by this project); verify runtime code against `safe-deployments` hashes; create a 2-of-3 Safe; read back singleton, owners, threshold; record addresses and tx hashes.
- [ ] Deploy `TimelockController`: Safe as sole proposer and canceller, `EXECUTOR_ROLE` granted to the zero address, timelock as its own admin; setup admin renounces.
- [ ] Temporary genesis owner transfers validator-contract ownership to the timelock and loses all authority.

## Executor scope

- [ ] Any account can execute a ready operation in M0. Once M1 account permissioning is on, only permitted accounts can submit the execution transaction; record this as an M1 test.

## Tests

- [ ] 2-of-3 Safe threshold (one signature is insufficient).
- [ ] Temporary genesis owner loses control: its validator-contract calls revert after the transfer.
- [ ] Four-validator floor.
- [ ] Minimum delay enforced; delay changes go through the timelock and wait out the current delay.
- [ ] Executing before the operation is ready reverts.
- [ ] Executing with altered calldata reverts (different, unscheduled operation ID).
- [ ] Execution by an approved account succeeds.
- [ ] Predecessor ordering: a dependent operation cannot execute before its predecessor.
- [ ] Cancellation: a cancelled operation cannot execute; it returns to `Unset` and can be rescheduled with the same ID, which must wait a full new delay.
- [ ] An executed (`Done`) operation ID can never be scheduled again.
- [ ] Foundry EVM target is not newer than the genesis fork.
- [ ] Largest M0 deployments fit under the per-transaction gas cap.

## Integration run

- [ ] Start the 5th Besu node and confirm it is fully synced **before** the add-validator operation executes.
- [ ] Schedule, wait, and execute adding the 5th validator; verify blocks continue.
- [ ] Schedule, wait, and execute removing it; verify blocks continue.

## Documentation

- [ ] `UPGRADING.md`: rolling, one-validator-at-a-time Besu upgrade procedure (exercised in M6). The image is defined once in `compose.yaml`, so the procedure needs a per-node image override. After any image change, check that `/opt/besu/bin/besu-entry.sh` still exists in the new image, because our Compose entrypoint calls it directly.
