# Design decisions

## M0: QBFT validator management

- **Context:** The network needs to add and remove validators with explicit approval and a review delay.
- **Options:** Besu block-header voting, or contract-based validator selection.
- **Choice:** Use contract-based selection, with a 2-of-3 Safe as the only proposer and canceller for an OpenZeppelin `TimelockController`. The Safe and timelock are deployed after the network starts; a temporary genesis owner transfers validator-contract ownership to the timelock, then gives up control. Governance keys are separate from validator node keys.
- **Rejected option:** Block-header voting can add and remove validators through `qbft_proposeValidatorVote`; a majority of existing validators must propose the same change. It was rejected because it does not enforce the required EVM-level Safe approval and timelock policy, not because membership changes require a genesis transition.
- **Executor:** Grant `EXECUTOR_ROLE` to the zero address. Anyone can trigger an operation only after it has been approved and becomes ready; the executor cannot alter its target or calldata. In M0 this means any account able to transact. Once M1 account permissioning is enabled, only approved accounts can submit the execution transaction.
- **Ordering:** Use the timelock operation's predecessor parameter for dependent changes, such as adding a validator before removing another, so they cannot execute out of order.
- **Timelock administration:** The timelock administers itself after setup. Its optional setup admin renounces its role once configuration is complete. Changing the minimum delay is itself an operation scheduled through the timelock, so the current delay applies to a delay change.
- **Validator floor and quorum:** The validator contract rejects a removal that would leave fewer than four validators. Four validators require three signatures and tolerate one unavailable/faulty validator. Five require four signatures and still tolerate only one; adding a fifth does not raise QBFT's fault tolerance to two. The fifth node must be running and synced with the network before its addition executes.
- **Consequences and checks:** Contract selection requires the validator contract address in QBFT configuration and its initial validator set in genesis storage. M0 will add a fifth validator only after the fifth node is running and synced, verify blocks continue, remove it, and verify blocks continue again. Tests will cover the readiness gate, the 2-of-3 threshold, the temporary genesis owner's loss of control (its validator-contract calls revert after the ownership transfer), the four-validator floor, delay enforcement, cancellation, execution by an approved account, rejection of execution before the operation is ready, rejection of execution with altered calldata (which yields a different, unscheduled operation ID), and predecessor ordering. OpenZeppelin computes an operation ID from its target, value, calldata, predecessor, and salt. Cancelling resets that operation to `Unset`, so the Safe can schedule it again with the same ID and a fresh full delay; a different salt produces a different ID. Tests will confirm a cancelled operation cannot execute unless rescheduled, an executed (`Done`) ID cannot be scheduled again, and a rescheduled operation must wait through a fresh delay.

## M0: Timelock duration

- **Context:** Governance changes need time for review and cancellation before execution.
- **Options:** A local-only short delay or a longer production-style review window.
- **Choice:** Read the minimum delay from configuration. Use 60 seconds for the local network and document 24–48 hours for a production-style network.
- **Consequences:** Local integration tests can exercise the complete schedule/wait/execute lifecycle without making the delay a hard-coded contract assumption. A production-style 24–48 hour window allows participants time to review and cancel a change; it is a governance recommendation, not a production security guarantee. Since the timelock administers itself, changing the delay must also be scheduled and wait out the currently configured delay.

## M0: Solidity dependency pinning

- **Context:** Foundry libraries (starting with `forge-std`) must resolve to the same source on every machine.
- **Options:** Git submodules installed by `forge install`, or Foundry's Soldeer package manager.
- **Choice:** Git submodules under `lib/`, each pinned to a release tag. `forge-std` is pinned to `v1.17.0` (`f3dae6e6ee381f25eb6a246f7da9b85c91a68219`).
- **Consequences and checks:** The repository records each dependency as an exact commit (a gitlink); `foundry.lock` records the tag and commit Foundry installed. Both are committed. After every install, check that `git ls-files -s lib/<dep>` matches the commit in `foundry.lock`: during the `forge-std` install, Foundry 1.8.5 staged the default branch's latest commit while checking out the tag, and the mismatch had to be fixed by re-staging the submodule. Fresh clones need `git clone --recursive` or `git submodule update --init`.

## M0: Besu image pinning

- **Context:** All four validators must run the same reproducible Besu build.
- **Options:** A floating image tag or an explicit release tag and immutable digest.
- **Choice:** Pin `hyperledger/besu:26.11.0@sha256:3d6ac0368d449c13c4ba075acac90d6b96afa5b3113295385d88c4d5122c8808`. This is the multi-platform OCI index digest listed for the `26.11.0` tag. Define the image once in the Compose configuration and share it across all four validator services.
- **Consequences:** Updating Besu requires an explicit tag and digest change. Docker can select the appropriate architecture-specific image from the pinned index.
- **References:** [Besu 26.11.0 release](https://github.com/besu-eth/besu/releases/tag/26.11.0); [Docker Hub image tag metadata](https://hub.docker.com/v2/repositories/hyperledger/besu/tags/26.11.0).

## M0: Docker Compose network

- **Context:** Four validators must find each other deterministically, expose as little as possible to the host, and be wiped and restarted cleanly.
- **Choice:** One Compose file (`compose.yaml`). The pinned image and shared Besu settings are defined once in a YAML anchor and merged into each node. Settings are passed as `BESU_*` environment variables rather than CLI flags, because the image's entry script joins CLI arguments into one string and re-splits them.
- **Peering:** Fixed container IPs on a dedicated `172.30.10.0/24` bridge network, peer discovery disabled, peers listed in a static-nodes file, each node advertising its own fixed IP (`p2p-host`), and P2P connections restricted to that subnet (`net-restrict`). P2P ports are not published to the host.
- **RPC exposure:** Each node's JSON-RPC HTTP port is published on `127.0.0.1` only (host ports 8545–8548). All nodes enable only `ETH,NET,WEB3`; node1 alone also enables `QBFT`. Host allowlist is `localhost,127.0.0.1`; CORS origins are `none`.
- **Keys and data:** Each node key, the genesis file and the static-nodes file are bind-mounted read-only. Chain data lives in one named volume per node, so `docker compose down -v` wipes the chain without touching keys or config.
- **Key permissions:** The host key stays mode `600`, owned by the host user. It is mounted read-only at a staging path; before Besu starts, the container's root copies it into a memory-only tmpfs (`/opt/besu/keys`, mode `0700`, owned by `besu`) as a `0400` file owned by the image's `besu` user (uid 1000), then runs the image's normal entry script. Root can read the staged file on standard Docker because it holds `CAP_DAC_OVERRIDE`; under rootless Docker, container root maps to the host user who owns the file. Rejected: making the host key world-readable (`644`), which exposes it to every local user; `chown`-ing it to uid 1000, which needs `sudo` and differs per CI runner; and running the container as the host user, which skips the entry script's ownership fix for the named data volume. Limitation: Docker with user-namespace remapping maps container root to an unprivileged uid that cannot read the key. On SELinux hosts the mounts need a relabel option.
- **Sync mode:** Set `FULL` explicitly. Besu already defaults to full sync on QBFT networks; snap sync would require existing nodes to serve snap data. In FULL mode `--sync-min-peers` has no effect (Besu 26.11 syncs from the best available peer and logs a warning if the option is set), so it is left unset. Its default of 5 can still appear in a "Waiting for 5 peers minimum" log line, which is cosmetic.
- **Health:** Each node's healthcheck calls Besu's `/readiness` endpoint (default: at least one peer, within two blocks of the best known block). Readiness is not proof of block production; tests check block height separately.
- **Restarts:** `restart: "no"`, so a validator stopped in a fault scenario stays stopped.
- **Consequences and checks:** Docker creates an empty directory in place of a missing bind-mounted file, so the network must never be started before keys, genesis and static-nodes exist. At first start, verify that discovery (DiscV4 and DiscV5, both on by default since Besu 26.10) is off and that `net_version` equals the chain ID.
- **References:** [Besu start node: BFT networks use full sync by default](https://docs.besu-eth.org/private-networks/get-started/start-node); Besu 26.11.0 source, `BesuCommand.java` (`--sync-min-peers is ignored in FULL sync-mode`) and `FullSyncTargetManager.java`; [Besu readiness endpoint](https://docs.besu-eth.org/public-networks/how-to/use-besu-api/json-rpc).

## M0: Chain ID

- **Context:** Genesis and `--network-id` need a chain ID. Wallets and signing tools use it to prevent cross-chain replay of signed transactions (EIP-155).
- **Choice:** `1112026`, checked as unregistered in the public chainid.network registry and on chainlist.org (common development IDs `1337` and `31337` and the nearby `2026` are registered to other chains).
- **Consequences:** The same value must appear in genesis `chainId` and `BESU_NETWORK_ID`.

## M0: Solidity compiler and EVM target

- **Context:** The compiler must be current while its emitted opcodes remain supported by the Besu network.
- **Choice:** Pin Solidity `0.8.38` and explicitly set Foundry's `evm_version` to `osaka`. Solidity 0.8.38's compiler default is Osaka; Foundry 1.8.5's own default is Prague. Besu 26.11 supports Osaka in genesis, so configure the same fork at genesis rather than relying on either tool's default.
- **Scope:** These settings compile only our own contracts and OpenZeppelin's `TimelockController`. Safe is not compiled by this project (see Safe deployment).
- **Compatibility check:** Add a check that fails when the configured Foundry EVM target is newer than the fork active in the network genesis configuration.
- **EIP-7702 consequence:** Prague introduced EIP-7702, which allows an EOA to delegate execution to contract code; Osaka includes it. M1 account permissioning and M2 identity/compliance checks must account for allowlisted EOAs whose delegated code can affect how they act.
- **References:** [Solidity 0.8.38 release](https://github.com/argotorg/solidity/releases/tag/v0.8.38); [Solidity EVM targets](https://docs.soliditylang.org/en/latest/using-the-compiler.html#setting-the-evm-version-to-target); [Foundry compiler configuration](https://getfoundry.sh/config/reference/solidity-compiler); [Besu genesis items](https://docs.besu-eth.org/public-networks/reference/genesis-items); [EIP-7702](https://eips.ethereum.org/EIPS/eip-7702).

## M0: Optimizer

- **Context:** Foundry disables the Solidity optimizer by default. Later contracts (the M2 ERC-3643 token and the M4 DvP contract) may approach the 24,576-byte contract size limit and the per-transaction gas cap.
- **Options:** Leave the optimizer off until size forces it, or enable it from the start.
- **Choice:** Enable the optimizer from the start with `optimizer_runs = 200`.
- **Consequences:** Tests always run against the same bytecode that is deployed; enabling the optimizer late would mean re-testing different bytecode. Optimized bytecode maps less directly to source lines, which makes low-level debugging harder, and solc's published list of known optimizer bugs must be checked for the pinned compiler.

## M0: Bytecode metadata

- **Context:** By default solc appends a CBOR-encoded metadata section to runtime bytecode. It contains the compiler version and an IPFS hash of the metadata JSON, which includes the compiler settings and the keccak256 hash of every source file used in the build.
- **Options:** Keep the default metadata (`bytecode_hash = "ipfs"`, `cbor_metadata = true`), or strip it (`bytecode_hash = "none"` and/or `cbor_metadata = false`) so bytecode depends only on the compiled logic.
- **Choice:** Keep the default metadata.
- **Consequences:** The validator contract's runtime bytecode, and therefore the genesis block hash, changes whenever any source file in the build changes, including comment-only or whitespace edits, imported library sources, and compiler settings. Nodes with different genesis files cannot join the same chain, so any such change means regenerating genesis and restarting the local network from scratch. In return, the deployed bytecode identifies exactly which sources and settings built it, which allows full source verification of both genesis and later deployments.

## M0: Validator contract in genesis

- **Context:** The QBFT validator contract must exist at block 0, so its code and initial state are placed in the genesis `alloc` instead of being deployed by a transaction.
- **Choice:** Genesis stores the contract's runtime bytecode and its storage slots directly; no constructor ever runs. Generate the storage entries from the compiler's storage layout (`extra_output = ["storageLayout"]`), never by hand.
- **Consequences and checks:** The validator contract must not use `immutable` variables, because their values are written into runtime code by the constructor; in genesis they would be zero. Any setup a constructor would do (initial validator set, temporary genesis owner) is written directly into storage. The generator fails if the artifact reports any immutable references, and recomputes slots from the layout on every run, so adding or reordering state variables cannot silently misplace values.

## M0: Validator contract design

- **Context:** Besu 26.11 reads the validator set by calling `getValidators() returns (address[])` on the contract through its transaction simulator, against the state after the parent block. Besu sorts the result but does not deduplicate it. If the call reverts or cannot be decoded, no node can determine the validator set and the chain halts; an empty set also halts it. A change made in block N takes effect from block N+1.
- **Options:** (A) a minimal custom contract; (B) OpenZeppelin `Ownable2Step` with `EnumerableSet.AddressSet`; (C) adapting Besu's reference contract, `ConsenSys/validator-smart-contracts`.
- **Choice:** Option A. Storage is `owner`, `pendingOwner`, `address[] validators` and `mapping(address => uint256) indexPlusOne` (index + 1, so 0 means "not a validator"), giving O(1) membership checks and swap-and-pop removal. Bounds are `constant` (inlined into bytecode, not stored), never `immutable`.
- **Rules:**
  - The set always holds between 4 and 32 validators, with no duplicates and no zero address. `getValidators()` never reverts.
  - Only the owner can add or remove validators or start an ownership transfer.
  - Ownership transfer is two-step: the owner nominates a pending owner, which must call `acceptOwnership`. Handing ownership to the timelock therefore requires a Safe-scheduled timelock operation, proving the Safe → timelock → contract path works before the temporary genesis owner loses control. A one-step transfer to a wrong address would freeze the validator set.
  - Ownership cannot be renounced; without an owner the validator set would be frozen.
  - The temporary genesis owner is a fresh key generated for this purpose only, separate from the validator node keys, the Safe owner keys and the deployer key. Until the handover completes it can change the validator set alone, with no Safe approval and no delay, so the handover to the timelock happens straight after the network starts, before anything else is deployed or run on the chain. Once the timelock has accepted ownership, the key has no authority and is not used again.
  - The cap of 32 keeps `getValidators()` cheap inside Besu's simulator.
  - Events are emitted for validator additions and removals and for ownership changes, for auditing and the M5 service.
- **Not upgradeable:** No proxy. A proxy adds an upgrade key that could replace the validator logic, and with it the rules above, in a single operation. If the contract ever becomes unusable, the recovery path is Besu's genesis `transitions` override of the validator set at a future block, which requires every node operator to stop, update genesis and restart — deliberately manual and network-wide.
- **Key rotation:** At exactly 4 validators the floor blocks removing first, so rotation is add-then-remove in one timelock batch (`scheduleBatch`/`executeBatch`), which runs both calls in one transaction. The intermediate 5-validator state never reaches a block boundary, so Besu only ever sees the old set and then the new set. The incoming node must be running and synced before the batch executes. At exactly 32 validators the cap blocks adding first, so rotation there is remove-then-add in one batch.
- **Rejected option B:** Audited building blocks, but genesis bytecode would depend on the OpenZeppelin version, `renounceOwnership` would need overriding, and the set's internal struct layout adds generator complexity without adding guarantees we need.
- **Rejected option C:** Besu's documented example, but archived (2026-09-14), written for solc 0.8.7 / Byzantium with Truffle, and built around a vote among allowlisted accounts — the model rejected in favour of Safe approval plus timelock.
- **Tests:**
  - Unit tests for each function and failure case, including rotation as a timelock batch at 4 validators (add-then-remove) and at 32 validators (remove-then-add).
  - Invariant tests: the length is always between 4 and 32; no duplicates or zero addresses; `indexPlusOne` always agrees with the array; `getValidators()` never reverts; only the owner changes state.
- **References:** Besu 26.11.0 source: `ValidatorContractController.java`, `TransactionValidatorProvider.java`, `QbftValidatorsValidationRule.java`; [Besu QBFT configuration](https://docs.besu-eth.org/private-networks/how-to/configure/consensus/qbft); [ConsenSys validator-smart-contracts (archived)](https://github.com/ConsenSys/validator-smart-contracts).

## M0: Per-transaction gas cap

- **Context:** The QBFT network limits transaction gas independently of its block gas limit.
- **Choice:** Keep and explicitly set Besu's EIP-7825 `pertxgaslimit` to `16777216` (`2^24`) gas; do not disable it.
- **Consequences and checks:** The cap applies by default when `pertxgaslimit` is omitted, and applies even when the block gas limit is larger. Check that the largest M0 contract deployments fit below the cap. M4 settlement batches must also fit in one capped transaction; bound batch size and preserve atomicity rather than splitting a settlement's legs across transactions.
- **References:** [Besu QBFT configuration](https://docs.besu-eth.org/private-networks/how-to/configure/consensus/qbft); [EIP-7825](https://eips.ethereum.org/EIPS/eip-7825).

## M0: P-256 signature verification

- **Context:** Institutional signers may later use hardware-backed secp256r1 (P-256) keys.
- **Choice:** Keep Osaka active, which makes Besu 26.11's EIP-7951 P256VERIFY precompile available at `0x100`.
- **Consequences:** The precompile verifies signatures; signing remains off-chain or in a hardware signer. This is a future capability, not part of M0 settlement behavior.
- **References:** [Besu 26.11.0 Osaka precompile registry](https://github.com/besu-eth/besu/blob/26.11.0/evm/src/main/java/org/hyperledger/besu/evm/precompile/MainnetPrecompiledContracts.java); [EIP-7951](https://eips.ethereum.org/EIPS/eip-7951).

## M0: Test-contract deployment

- **Context:** The test contract must be deployable to the Besu network through a repeatable workflow.
- **Options:** A Foundry deployment script or a direct `forge create` command.
- **Choice:** Use a Foundry script with broadcast.
- **Deployment inputs:** Read the RPC URL from network configuration. Use a deployer key stored in a Foundry encrypted keystore; never put the raw private key in configuration.
- **Post-deployment checks:** Confirm the deployed address has code and successfully read back a known value from the deployed contract.
- **Address output:** Write deployed contract addresses and chain metadata to a per-network JSON file for the M5 Rust service.
- **Consequences:** Deployment steps are versioned and can be extended as the network contracts are added, while the same output provides a stable handoff to the off-chain service.

## M0: Safe deployment

- **Context:** The validator-management Safe must use identifiable, verifiable official contract code on the private chain.
- **Options:** A custom multisig implementation or the official Safe contracts.
- **Choice:** Pin the latest stable official Safe Smart Account release checked for M0, `v1.5.0`. Deploy the official singleton and proxy factory from Safe's published compiled artifacts, then create a Safe proxy with three separate governance owners and a threshold of two. Do not compile Safe with this project's Foundry settings: a different compiler version or settings produce different bytecode, which can never match the published code hashes. The exact source of the published bytecode will be verified at the Safe deployment step.
- **Verification:** Use the official `safe-deployments` v1.5.0 metadata and code hashes. Record the pinned release/artifact identity, deployed addresses, and transaction hashes. Verify deployed runtime code against the published hashes, and read back the Safe proxy's singleton, owners, and threshold.
- **Consequences:** The Safe is deployed after network startup, not embedded in genesis. The temporary genesis owner transfers validator-contract ownership to the timelock after the Safe and timelock are configured, then loses its authority.
- **References:** [Safe Smart Account v1.5.0 release](https://github.com/safe-fndn/safe-smart-account/releases/tag/v1.5.0); [official Safe deployment artifacts](https://github.com/safe-global/safe-deployments/tree/main/src/assets/v1.5.0).

## M0: Rolling upgrades

- **Context:** Besu upgrades must not take down the network unnecessarily.
- **Choice:** Document a rolling procedure that upgrades one validator at a time and confirms block production after each validator returns.
- **Consequences:** The procedure will be documented in `UPGRADING.md` and exercised as a network-fault scenario in M6.
- **M6 note:** `compose.yaml` defines the Besu image once, in the shared `x-besu-node` block, so changing it upgrades all four nodes at once. A rolling upgrade therefore needs a per-node image override (for example a Compose override file that sets `image` on one service), applied and verified one node at a time, before the shared image is finally updated.

## References checked

- [Besu QBFT configuration and validator management](https://docs.besu-eth.org/private-networks/how-to/configure/consensus/qbft)
- [OpenZeppelin TimelockController access-control guide](https://docs.openzeppelin.com/contracts/5.x/access-control#delayed_operation)

## M0: ValidatorSet ownership details

- **Context:** The design requires two-step ownership with no renounce. Two edge cases needed a decision: how to withdraw a nomination, and what `acceptOwnership` does when nothing is pending.
- **Options:** (A) reject `transferOwnership(address(0))`, so a bad nomination can only be overwritten with another address; (B) accept `address(0)` as "cancel the pending transfer", as OpenZeppelin `Ownable2Step` does.
- **Choice:** B. `transferOwnership(address(0))` clears `pendingOwner`. `acceptOwnership` reverts with `NotPendingOwner` when `pendingOwner` is zero, so `owner` can never become zero even for a caller at `address(0)`. There is no `renounceOwnership` function at all.
- **Consequences:** The owner can withdraw a mistaken nomination without naming anyone else. The zero check was added after a unit test (`test_transferOwnership_zeroCancelsButNeverRenounces`) showed that without it a call from `address(0)` would succeed and set the owner to zero. No key for `address(0)` is known, but the contract no longer depends on that.

## M0: Foundry version and invariant profiles

- **Context:** The installed Foundry is now 1.9.0 (the dependency-pinning note above was observed on 1.8.5). Invariant campaigns at Foundry's default 256 runs × depth 500 took about 140 s for ValidatorSet alone.
- **Choice:** The default profile runs invariants at 64 runs × depth 256 for the edit-test loop. `FOUNDRY_PROFILE=deep` runs 256 × 500 and is run before each milestone commit.
- **Consequences:** Foundry 1.9.0 runs all `invariant_*` functions of one test contract in a single shared campaign and reports it as one test; the per-invariant PASS/FAIL lines are still printed. Each invariant suite is mutation-checked once by hand (break the contract, confirm an invariant fails, restore), so a suite that can never fail is caught.
