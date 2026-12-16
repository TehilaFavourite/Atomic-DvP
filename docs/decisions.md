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

## M2: Ownership and roles for the token contracts

- **Context:** The registry, compliance, bond and (M3) cash contracts each need a governance authority and day-to-day operators. A lost or stolen operator key must not be fatal.
- **Options:** (A) OpenZeppelin `AccessControl` with role hashes; (B) a small hand-written base: one two-step owner plus a set of agents, the model ERC-3643 itself uses (`Ownable` + `AgentRole`); (C) a single owner key that does everything.
- **Choice:** B. `src/access/TwoStepOwned.sol` (two-step transfer, no renounce, same rules as `ValidatorSet`) and `src/access/AgentRole.sol` (`addAgent`/`removeAgent` by the owner). The owner is meant to be the governance timelock or Safe; agents are operational keys. The owner is not an agent unless it appoints itself.
- **Consequences:** Two authority levels, easy to read and explain. A lost or compromised agent key is dismissed and replaced by the owner, with no migration. There are no fine-grained roles: every bond agent can mint, burn, freeze, pause and force-transfer. A production system would split these (ERC-3643 v4.1 added per-agent restrictions). `ValidatorSet` does not inherit the base because it lives in genesis and cannot rely on a constructor.

## M2: Identity registry

- **Context:** ERC-3643 (status Final; reference implementation T-REX 4.1.3 checked on 2026-12-16) verifies an investor by reading signed claims from the investor's ONCHAINID contract and checking them against a trusted-issuers registry and a claim-topics registry.
- **Options:** (A) reproduce ONCHAINID, claims and both registries; (B) an attestation registry: an agent (the KYC provider's key) writes a record per wallet.
- **Choice:** B. `IdentityRegistry` stores `registered`, `country` (ISO 3166-1 numeric) and `expiry` per wallet. `isVerified(wallet)` is `registered && block.timestamp < expiry`.
- **Consequences:** The rule the token depends on is the same (`isVerified(to)` at transfer time), and verification can lapse on its own, which gives M4 its "investor fails compliance at settlement time" case. What is lost: identities are per wallet, not per investor (no multi-wallet identity, no `recoveryAddress`); there is no cryptographic proof of who attested what, only the agent's transaction; trust rests entirely on the agent keys.
- **EIP-7702:** A registered EOA can delegate to contract code. The checks are on the `from` and `to` addresses, so delegated code cannot move bonds to an unverified address. It can make a verified wallet act as a wrapper that passes economic exposure to third parties, which is the same risk as verifying any contract wallet and is a KYC-policy matter. Recorded for the M7 threat model.

## M2: Compliance

- **Context:** ERC-3643 separates "is the investor verified" (registry) from "does this transfer respect the offering rules" (compliance). The reference `ModularCompliance` plugs in modules and is notified of every transfer, mint and burn through `transferred`, `created` and `destroyed` hooks, so modules can keep state.
- **Options:** (A) modular compliance with hooks; (B) one contract, fixed rules, view-only `canTransfer`.
- **Choice:** B, with two stateless rules: blocked receiver countries and a maximum balance per wallet (0 = no limit). `canTransfer` fails closed (returns false) until the token is bound, and never reverts.
- **Consequences:** No hooks means no stateful rules (holder-count caps, daily volume limits). New rules need a new compliance contract, switched with `BondToken.setCompliance`. The holding limit is per wallet, so an investor with two registered wallets could hold twice the limit; fixing that needs per-investor identities.

## M2: Bond token

- **Choice:** ERC-20 written from scratch with `decimals = 0` (one token is one whole bond). `transfer`/`transferFrom` check, in order: not paused, sender not frozen, receiver not frozen, receiver verified, compliance allows, then balance. Only the receiver's identity is checked, as in the ERC-3643 specification. `mint` requires a verified, compliant receiver. `burn` bypasses all checks. `forcedTransfer` bypasses pause, freezes and compliance but still requires a verified receiver.
- **Spender needs no identity:** `transferFrom` checks `from` and `to`, never `msg.sender`. The M4 DvP contract moves bonds seller to buyer directly through allowances and never holds them, so it needs no registry entry.
- **Differences from the reference implementation, all deliberate omissions:** no partial freezes (`freezePartialTokens`), no batch functions, no `recoveryAddress`, no ONCHAINID for the token itself, no upgradeable proxies, custom errors instead of revert strings, an explicit `ForcedTransfer` event, and an unlimited allowance (`type(uint256).max`) that is not decremented.
- **References:** [ERC-3643](https://eips.ethereum.org/EIPS/eip-3643); [T-REX releases](https://github.com/ERC-3643/ERC-3643/releases).

## M3: Tokenised deposit, roles and issuer key loss

- **Context:** The cash leg is a bank deposit token. Only approved accounts may hold or move it, and an issuer role mints and burns. We must decide how roles are managed and what happens if the issuer key is lost.
- **Options:** (A) one issuer key that also owns the contract; (B) governance owner plus replaceable issuers, reusing `TwoStepOwned` + `AgentRole`; (C) OpenZeppelin `AccessControl` with separate minter, burner and allowlist roles.
- **Choice:** B. `TokenisedDeposit` inherits `AgentRole`; its agents are the issuers. Issuers approve accounts (`setAllowed`), `mint` and `burn`. The owner (governance Safe or timelock) appoints and dismisses issuers and does nothing else.
- **Issuer key lost:** nothing is bound to a particular issuer key. Governance calls `removeAgent(old)` and `addAgent(new)` and operations continue. **Issuer key stolen:** until dismissed, the thief can approve accounts, mint and burn without limit. After dismissal the key is powerless, and a new issuer can remove the thief's accounts from the allowlist and burn what was minted, as long as it has not already been spent with honest counterparties. Losing the governance key is covered by the Safe's 2-of-3 threshold.
- **Transfer rule:** both sender and receiver must be approved (the bond checks only the receiver). A deposit token is the bank's liability to its own customers, so an off-boarded account can neither pay nor be paid; its balance stays until an issuer burns it against an off-chain payout. The `transferFrom` spender need not be approved, so the DvP contract can move cash without being a bank customer.
- **Units:** `decimals = 2`; one unit is one penny. No pause function: removing an account from the allowlist is the per-account stop, and dismissing issuers stops minting.
- **Consequences:** A single issuer role holds allowlist, mint and burn powers together, with no mint cap or rate limit. A production design would split these and add limits; recorded in the threat-model notes.

## M4: DvP settlement model

- **Context:** Bond and cash must settle atomically: both legs move, or neither. The contract must handle expiry, insufficient cash, an investor failing compliance at settlement time, double settlement and a party cancelling after affirming.
- **Options:** (A) escrow: each party deposits its asset into the DvP contract, which swaps them; (B) allowance pull: each party approves the DvP contract, and `settle` pulls both legs with `transferFrom` in one transaction; (C) hash time-locked contracts.
- **Choice:** B. `DvP.settle` calls `bond.transferFrom(seller, buyer, …)` then `cash.transferFrom(buyer, seller, …)`. If either call fails the whole transaction reverts, which undoes the other leg.
- **Why not escrow:** the DvP contract would have to hold bonds and cash, so it would need an entry in the identity registry and on the bank allowlist as if it were an investor and a customer. Assets would be locked from affirmation to settlement, and cancel and expiry would need refund paths, each a place for funds to get stuck. With allowances the contract never holds anything, and compliance is checked by the tokens at the moment of settlement against the real seller and buyer. **Why not HTLCs:** they solve atomicity across two ledgers; here both tokens are on one chain, where a single transaction is already atomic.
- **Cost of the choice:** nothing is reserved. A party can spend its balance or remove its allowance after affirming, so settlement can fail where an escrow design would have guaranteed it. Affirmation is consent, not a guarantee of delivery.
- **Instruction id:** chosen by the proposer (`bytes32`) and never reusable, in any state. The M5 service derives it from the matched orders, so proposing the same trade twice reverts with `InstructionExists`. This is the on-chain half of M5's idempotency.
- **Who can do what:** `propose`: an operator (an agent appointed by governance) or either party; proposing never affirms. `affirm`: only the seller and the buyer, each for itself. `settle`: anyone, once both have affirmed and before expiry; the caller cannot alter the trade, and either party can settle if the service is down. `cancel`: either party, at any point before settlement. `expire`: anyone, after expiry. Operators cannot affirm, cancel, or move assets.
- **Unilateral cancel:** real settlement systems require both sides to agree to cancel a matched instruction. Here a party could always block settlement by removing its allowance, so a bilateral rule would add nothing; an explicit `cancel` is at least visible on-chain.
- **Failure handling:** no `Failed` state. A failed settlement reverts with `BondLegFailed(id, reason)` or `CashLegFailed(id, reason)`, where `reason` is the token's own error (for example `NotVerified(buyer)` or `InsufficientBalance(…)`). The instruction stays `Affirmed` and can be retried until expiry, cancelled, or left to expire. A stored `Failed` state would need the transaction to succeed, which means catching the failure without reverting, and then the first leg would have to be reversed by hand.
- **Expiry:** `affirm` and `settle` compare `block.timestamp` with `expiry` (exclusive), so an expired instruction is dead without any transaction. `expire()` only records it in storage and emits an event; `stateOf()` reports `Expired` either way.
- **Re-entrancy:** the state is set to `Settled` before the token calls (checks-effects-interactions), and both tokens are fixed at construction (`immutable`) and written by this project. No separate re-entrancy guard. A test with a re-entering token confirms the inner `settle` fails with `WrongState`.
- **Scope:** one bond and one cash token per DvP contract, one instruction per `settle` call. There is no batch settlement, so the per-transaction gas cap decision needs no batch bound.

## M0: Genesis file, forks and gas

- **Generated, not committed:** `scripts/gen-genesis.sh` builds `network/genesis.json` from the compiled `ValidatorSet` artifact, the four node addresses and the temporary genesis owner's address. The file is git-ignored because it changes whenever the bytecode does (see "Bytecode metadata"). The genesis timestamp is a fixed constant, so the same inputs always give the same genesis hash.
- **Generator safety checks:** it refuses to run if the artifact has any `immutableReferences` or link references, if the storage layout is not exactly `owner`, `pendingOwner`, `_validators`, `_indexPlusOne`, or if any variable is not at offset 0 of the expected type. Slots come from the layout; nothing is hard-coded.
- **Forks:** `berlinBlock`, `londonBlock`, `shanghaiTime`, `cancunTime`, `pragueTime` and `osakaTime` are all `0`. Besu's documentation does not show Osaka at genesis on QBFT, so this was verified by starting the network: Besu 26.11.0 logs `Protocol schedule created with milestones: [Osaka:0]` and produces blocks. It also logs `Skipping system contract request processors for PoA consensus … without system contract addresses`: the Prague system contracts (EIP-7002, EIP-7251) are not deployed and Besu skips them on QBFT. No `blobSchedule` or deposit contract address is needed.
- **Free gas:** genesis sets `zeroBaseFee: true` and every node runs with `--min-gas-price=0`. Options were free gas, or pre-funding every account in `alloc`. On a permissioned network, access is controlled by permissioning (M1), not by fees, and free gas means governance, deployer, operator and participant accounts need no balance. Consequence: nothing prices out spam; M1 account permissioning and the per-transaction gas cap are the controls. Transactions are sent as legacy with gas price 0.
- **QBFT timing:** `blockperiodseconds = 2`, `requesttimeoutseconds = 4`, `epochlength = 30000`, block gas limit 30,000,000, `pertxgaslimit = 16777216`.
- **extraData:** `0xe5a0…c0c080c0`, the value Besu documents for contract validator selection: RLP of 32 zero vanity bytes, no validators, no vote, round 0, no seals.
- **File sharing race:** the generator overwrites `genesis.json` in place instead of renaming a temporary file over it. With a rename, containers started immediately afterwards failed once with `genesis.json (No such file or directory)` under OrbStack.
- **Observed Besu behaviour:** rarely (once in about 130 blocks on one node) a validator logs `Failed validator smart contract call: unable to execute call at block N` while handling a consensus message a few milliseconds before block N is imported. Besu drops that one message; there was no round change and the chain continued. This is a timing race inside Besu, not a revert of `getValidators()`. Recorded so it is not mistaken for a contract fault.

## M0: Governance keys

- **Choice:** `scripts/gen-governance-keys.sh` creates five Foundry encrypted keystores in `network/keys/` (git-ignored): `genesis-owner`, `safe-owner-1..3` and `deployer`. A random password is stored beside them in `.password` (mode 600), so scripts can sign without prompting. The script checks that no governance key equals another or any validator key.
- **Consequences:** the encryption protects a keystore file that is copied or committed by mistake; it does not protect against someone who can read the directory. That is acceptable only for a disposable local network. In production each Safe owner key would be a separate hardware wallet held by a different person, and no password would sit next to a key.

## M0: Safe artifacts and timelock setup

- **Safe source:** the compiled artifacts come from the npm package `@safe-global/safe-smart-account@1.5.0`, and the expected code hashes from `@safe-global/safe-deployments@1.37.68` (`assets/v1.5.0`). `scripts/fetch-safe-artifacts.sh` pins both tarballs by sha512 integrity value, then checks that the artifact's runtime bytecode hashes to the published `codeHash` (`Safe`: `0xdda019cb…20f2`, `SafeProxyFactory`: `0x967dae4c…4529`). After deployment the on-chain code is hashed and compared again. The addresses differ from the canonical ones because the contracts are deployed by a plain `CREATE` from the deployer, not through Safe's singleton factory; the code is identical.
- **Safe setup:** three owners, threshold 2, no modules, no fallback handler, no guard.
- **Timelock admin:** the OpenZeppelin constructor takes an optional setup admin. Passing `address(0)` would mean no setup admin ever exists. The task list specifies that a setup admin renounces, so `script/DeployTimelock.s.sol` passes the deployer and renounces `DEFAULT_ADMIN_ROLE` in the next transaction, then checks every role. Nothing is configured in between; the constructor already grants the Safe both proposer and canceller roles. The window between the two transactions is a known weakness of this order, and `address(0)` would remove it.
- **OpenZeppelin:** `lib/openzeppelin-contracts` pinned to `v5.7.0` (`cab19933c33c2ad1d4c7a84864a3601dddfd16f3`). The staging mismatch described under "Solidity dependency pinning" happened again on Foundry 1.9.0 and was fixed the same way.
- **Fifth node:** `node5` is a Compose service behind the `node5` profile, so a plain `docker compose up` starts only the four genesis validators.

## M1: Node and account permissioning

- **Context:** Restrict which nodes can join and which accounts can transact. Besu's permissioning options have changed over time, so the current documentation and the 26.11.0 binary were checked first (2026-12-16).
- **Options found:** Besu 26.11.0 offers only local, file-based permissioning: `--permissions-nodes-config-file-enabled` and `--permissions-accounts-config-file-enabled`, reading `nodes-allowlist` and `accounts-allowlist` from a TOML file. Onchain (smart-contract) permissioning is no longer in the documentation or the CLI. The other route is writing a Besu plugin.
- **Choice:** Local file-based permissioning for both nodes and accounts. `scripts/gen-permissions.sh` generates `network/permissions_config.toml` (git-ignored, because it lists locally generated addresses): the enodes of `node1..node5`, and every key in `network/keys/` except `outsider` and `genesis-owner`. Every node gets the same file.
- **How the file reaches Besu:** Besu refuses to start if it cannot write the allowlist file (`ERROR_ALLOWLIST_PERSIST_FAIL`), so a read-only bind mount does not work. The host file is mounted read-only at a staging path and the container entrypoint copies it to `<data-path>/permissions_config.toml`, Besu's default location, on every start. The host file stays the single source of truth. The `PERM` RPC API is not enabled, so the lists cannot be changed at runtime: changing them means regenerating the file and restarting nodes one at a time.
- **node5:** on the node allowlist from the start, since it is an approved node that is simply not always running. This is what the M0 note "node5 must be on the node allowlist before it can connect" required.
- **What account permissioning actually enforces (from the docs):** a node checks the sender when a transaction arrives by RPC, when it arrives by gossip, and when the node builds a block. It does **not** check transactions inside blocks produced by other validators. So the allowlist holds only while every validator enforces it; one validator with a different list can put any sender's transactions into its blocks. Besu recommends, but does not require, identical lists.
- **Executor scope (from M0):** with account permissioning on, the timelock's open executor role means "any allowlisted account". Tested: an unlisted account cannot submit `timelock.execute`.
- **EIP-7702 finding (tested, `scripts/test-permissioning.sh` step 6):** account permissioning checks only the transaction sender. An account that is not on the allowlist can sign an EIP-7702 authorization off-chain; when an allowlisted account sponsors a type-4 transaction carrying it, the unlisted account gets delegated code and its nonce advances, and any later call to it runs that code with the unlisted account as `msg.sender`. The unlisted account never sends a transaction. So the allowlist controls who may *send*, not which accounts may *act*.
- **Consequences of the finding:** every such action needs an allowlisted sponsor, who is identifiable. The application-level controls do not rely on the sender allowlist: the bond checks the identity registry, the cash token checks its own allowlist, DvP checks seller and buyer, and each role check is on `msg.sender`. An unlisted account still cannot hold bonds or cash. What it can do, through a sponsor, is call permissionless functions (`DvP.settle`, `DvP.expire`, `timelock.execute`), which were designed to be safe for anyone to call. Closing the gap at network level would need a Besu plugin that rejects type-4 transactions or checks authorization signers.
- **Tests:** `scripts/test-permissioning.sh`: an allowlisted account transacts; an unlisted account is refused by all four nodes (`-32007 Sender account not authorized to send transactions`); an unlisted node with the right genesis, subnet and static-nodes file gets 0 peers and stays at block 0; node5, on the list, peers with all four; and the EIP-7702 case above.
- **References:** [Besu permissioning overview](https://docs.besu-eth.org/private-networks/concepts/permissioning); [local permissioning](https://docs.besu-eth.org/private-networks/how-to/use-local-permissioning); [EIP-7702](https://eips.ethereum.org/EIPS/eip-7702).

## M6: System invariants and fault scenarios

- **Invariant design:** `test/invariant/System.invariant.t.sol` runs every kind of action against the deployed system at once: DvP lifecycles, direct transfers of both tokens, mints, burns, forced transfers, KYC changes, freezes, pauses, allowlist and compliance changes, and time passing. Because balances change for many reasons, atomicity is checked per call: the handler snapshots every party's balances and both total supplies around each `settle`, and records a violation if a successful settle did not move exactly the instruction's two amounts between exactly its two parties, or if a failed settle changed anything. The M4 suite (`DvP.invariant.t.sol`) checks the same property a second way, against a running ledger with no other activity.
- **Invariants:** each token's supply equals minted minus burned and equals the sum of balances; no settle attempt changes a total supply; no instruction settles one leg without the other; an expired instruction never settles; no instruction settles twice; the DvP contract never holds assets.
- **Mutation checks:** every invariant suite was run once against a deliberately broken contract to confirm it can fail (removed slot clearing in `ValidatorSet`; removed identity and compliance checks in `BondToken`; removed the sender allowlist check in `TokenisedDeposit`; swallowed cash-leg failure and removed expiry check in `DvP`). All were caught. This is manual, not automated.
- **Fault scenario (`scripts/fault-validators.sh`):** stop one validator: 9 blocks in 30 s instead of 15, and transactions still mine. Stop a second: no blocks, both survivors stay on the same head, a submitted transaction stays pending. Restart one: the chain resumes by itself and the pending transaction is mined.
- **Finding, recovery time grows with halt time:** QBFT doubles the round timeout after every failed round (`requesttimeoutseconds = 4`, so 4, 8, 16 … seconds). After a 40 s halt the chain resumed 67 s after the third validator returned. After an accidental halt of about 10 minutes the survivors were in round 8 with a 1024 s timer; the restarted validators missed that round-change broadcast and had to climb to round 8 on their own timers, and the chain resumed about 9 minutes after they returned. A halt is safe (no fork, no lost transactions) but recovery is not instant, and an operator who restarts all validators together gets back to round 0 sooner than one who waits.

## M5: Settlement service

**Context.** The build order asks for a minimal Rust service: match orders, submit settlement, and never settle twice after a restart or retry. Versions checked on crates.io on 2026-12-16: `alloy` 2.8.0, `thiserror` 2.0, `tokio` 1.54, built with rustc 1.94.1. Nothing used here is deprecated in alloy 2.8 (`ProviderBuilder::connect_http`, `sol!` with `#[sol(rpc)]`, `PrivateKeySigner::decrypt_keystore`).

**Where does the service keep its state?**
- Options: (a) a local database of trades and their progress; (b) no local state, with the chain as the only record; (c) both, reconciled at start-up.
- Choice: (b). On each pass the service reads `DvP.stateOf(id)` and takes the single step that state calls for (`reconcile::next_action`): `None` → propose, `Proposed` → wait, `Affirmed` → settle, anything final → nothing.
- Consequences: a restart has nothing stale to trust and nothing to migrate. The cost is one or two reads per trade per pass, and no history beyond what the chain's events hold.

**How is "never settles twice" guaranteed?**
- The contract is the guarantee: `settle` flips `Affirmed` to `Settled` before the token calls and reverts in any other state, and an id can be proposed once ever. The service adds two things: trade ids are deterministic (`keccak256("atomic-dvp/trade/v1" ‖ 0x00 ‖ sell id ‖ 0x00 ‖ buy id)`), so the same match is always the same instruction; and it sends `settle` only when the chain says `Affirmed`, so a rerun normally sends nothing.
- **Superseded in part** by "M5 follow-up: single-use order ids" below: the trade id is now derived from two hashed order ids, and the contract also refuses a second instruction for an order.
- A failed or unanswered write is never resent blind. The loop logs it and re-reads the state on the next pass. Only reads are retried in place.
- Rejected: a client-side "already settled" flag file. It would be a second source of truth that can disagree with the chain.

**What does the service's key control?**
- Choice: the service holds only the operator key (a DvP agent). It can propose. It cannot affirm for a party (`NotParty`), and `settle` is permissionless anyway. Parties affirm with their own keys.
- Consequences: a stolen operator key can create spam instructions, but cannot move anyone's assets on terms they did not affirm.

**Instruction with our id but different terms.**
- Trade ids are predictable, and a party may propose its own instructions, so someone could occupy an id before the service does. The service compares seller, buyer and both amounts with its own match and stops with `TermsMismatch` if they differ. It never settles an instruction it did not match. Expiry is not compared: it differs between runs by design.
- Consequence: one participant can block one specific trade id (a nuisance, not a loss). Recorded in the threat notes.

**Matching rule.**
- Choice: the simplest deterministic rule. Buy orders in file order; each walks the sell orders in file order and fills against any sell priced at or below its limit, at the sell's price, with partial fills. No self-trades. Not price-time priority across the whole book; that was not the point of the milestone.
- **Superseded** by "M5 follow-up: single-use order ids" below. Matching no longer depends on file order and no longer fills orders in part.
- Consequence and limit (as first built; fixed by the follow-up below): matching is a pure function of the orders file. Appending orders is safe. Editing, reordering or deleting earlier orders between runs can change which pairs match, which creates new ids and could fill an order twice. A production service would persist fills or take orders from an append-only log.

**Transactions.** Legacy type with gas price 0, like the scripts, because the chain is free-gas. `alloy` estimates gas before sending, so a call that would revert is rejected with the contract's custom error and never reaches a block.

**Retries.** Exponential backoff (0.5 s doubling to 8 s, 6 attempts) on transport errors only. A JSON-RPC error response or a revert is the node's answer and is not retried. If the node stays down the service exits non-zero having sent nothing.

**Lints.** `clippy::unwrap_used` and `clippy::expect_used` are denied in `Cargo.toml`; `service/clippy.toml` allows them in tests only, which is the project convention.

**Tests.** 23 Rust unit tests, including an in-memory ledger with the contract's guards that can lose a response after the write took effect. Live: `scripts/demo-settlement.sh` runs the service three times around the parties' affirmations and checks balances, the operator's nonce and the contract state.

## M5 follow-up: single-use order ids

**Context.** As first built, an order's id was a name written in the orders file, matching walked the file in order, and the instruction id was derived from the pair of names. Idempotency therefore held per *pair*. If the file was reordered or edited between runs, an order that had already settled could be paired with a different counter-order, get a new instruction id, and be filled a second time (after both parties affirmed again). The service had no memory to stop it and the contract had no notion of an order.

**Options.**
- (A) Keep a local record of fills in the service.
- (B) Make the contract track how much of each order has been filled, and allow several instructions per order up to its quantity.
- (C) Make an order single-use on-chain: an order id can back one instruction, ever.

**Choice: C**, with order ids derived from the order's contents.
- **Order id** = `keccak256("atomic-dvp/order/v1" ‖ side ‖ account ‖ quantity ‖ price ‖ nonce)`, fixed-width fields (`service/src/orders.rs`, `order_id`). The nonce is 32 random bytes chosen when the order is placed. The id does not depend on the order's position in the file or on its label. Changing any field makes a different order; the same terms with a new nonce are a second order.
- **Instruction id** = `keccak256("atomic-dvp/trade/v2" ‖ sell order id ‖ buy order id)`.
- **Contract:** `DvP.propose` now takes `sellOrderId` and `buyOrderId`, records them in `instructionOfOrder`, and reverts with `OrderAlreadyUsed(orderId, instructionId)` if either has been used before, or `ZeroOrderId`. The record is never cleared: an order whose instruction was cancelled or expired is spent, and the party places a new order (new nonce). `OrdersConsumed` is emitted beside `InstructionProposed`.
- **Service:** before matching, `reconcile::plan` reads `instructionOfOrder` for every order in the file. Unused orders are matched with each other. A sell and a buy that the contract shows backing the instruction this service would have created for them are resumed. Any other used order is left out. Just before proposing, `reconcile::step` checks both orders again and drops the trade if one was used in the meantime.
- **Matching** is now a function of the *set* of free orders: buys by highest price, sells by lowest, ties by order id; a buy takes the first free sell of the same quantity at or below its limit from a different account.

**Why not A:** it is the second source of truth the service was designed to avoid, and it protects only against this service, not against another proposer. **Why not B:** it keeps partial fills, but the contract would have to know each order's quantity, which means either trusting the proposer's word or verifying the order's contents and signature on-chain. That is a signed-order design (EIP-712), a larger change than this milestone. C needs one mapping and no trust in the proposer.

**Consequences.**
- No order can reach a second instruction, whatever the service or its orders file does. This is enforced by the contract, so it also holds against a buggy or malicious proposer.
- **Orders fill whole or not at all.** Partial fills are gone: a buy for 6 does not take part of a sell for 10. This is the cost of C.
- An order that was proposed and then cancelled or expired cannot be reused. One party cancelling costs the other its order.
- Editing an order creates a new order. If it finds a free counter-order it becomes a new instruction, which settles only if both parties affirm it. The contract guarantees no order *id* is used twice; it cannot know that two ids were meant by a human to be "the same order".
- Order ids are not checked against anything on-chain: they are opaque references. Whoever may propose and knows an unspent order's id can spend it in a junk instruction. `propose` is open only to an operator or to an account naming itself as a party, and the id contains a random nonce, so in practice this is a compromised operator burning orders through proposals that expire. It cannot move assets, because both parties must affirm. EIP-712 signed orders would close it (`docs/threat-model.md`, "Unsigned orders").
- Trade ids are no longer predictable without the nonces, which also narrows the id-squatting issue recorded above.
- The `propose` signature changed, so the application contracts must be redeployed: `scripts/deploy-system.sh --redeploy`.

**Tests.** Solidity: nine `test_orderReuse_*` tests in `test/dvp/DvP.failures.t.sol` and `invariant_noOrderBacksTwoInstructions` in `test/invariant/DvP.invariant.t.sol`, whose handler draws order ids from a small pool so reuse is attempted. Rust (35 tests): matching is unchanged under every rotation and reversal of the file; replacing or editing the counter-order of a settled order proposes nothing; and `no_order_fills_twice_however_the_file_is_reordered_and_edited` runs 20 seeded campaigns of 60 rounds that reorder, add, delete and edit orders between service runs. Live: run 4 of `scripts/demo-settlement.sh`. Mutation checks: with the contract's check removed, seven unit tests and the invariant fail; with the fake ledger's order record disabled, the randomized Rust test fails.

## M5 follow-up: no partial fills, and a cancelled trade spends its orders

Both were consequences of the single-use order id above. They were reviewed on 2026-12-16 and accepted as design choices in their own right, so they are recorded separately.

### No partial fills

- **Context:** With one instruction per order id, an order cannot be filled by several smaller counter-orders.
- **Options:** (A) an order fills whole or not at all; (B) the contract tracks filled quantity per order and allows several instructions up to the order's size; (C) the service splits a large order into child orders with their own ids.
- **Choice:** A. Matching pairs a buy with a sell of the same quantity (`service/src/orders.rs`, `match_orders`).
- **Why not B:** the contract would have to know each order's size, and the only trustworthy source is the order itself, signed by its owner and verified on-chain (EIP-712). **Why not C:** child ids are chosen by the service, so the contract could not tell that the children add up to no more than the parent; the over-fill protection would be back in the service.
- **Consequences:** an order with no counter-order of exactly its size does not trade. A trader who wants to sell 10 to two buyers of 5 places two orders of 5. Partial fills come back together with signed orders, not before.

### A cancelled or expired trade spends its orders

- **Context:** `instructionOfOrder` could be cleared when an instruction is cancelled or expires, which would free the two orders to be matched again.
- **Options:** (A) never clear it; (B) clear it on cancel and expiry.
- **Choice:** A. `DvP._consumeOrder` writes the record once and nothing deletes it.
- **Why not B:** "used once" would become "used by one live instruction at a time", which depends on every state transition being right, and a proposer could cycle an order through propose and expiry for ever. With A the rule has no exceptions and the invariant is one line (`invariant_noOrderBacksTwoInstructions`).
- **Consequences:** after a cancel or an expiry both parties place new orders (same terms, new nonce) if they still want to trade. One party cancelling therefore costs the other its order, and a proposer that names an order in an instruction nobody affirms has spent it. Neither moves an asset. Tested: `test_orderReuse_rejectedAfterCancel`, `test_orderReuse_rejectedAfterExpiry` in `test/dvp/DvP.failures.t.sol`.

## M1 follow-up: the genesis owner and the account allowlist

- **Context:** The M1 decision excluded `genesis-owner` from the account allowlist because its job ends at the handover. That was written when the handover had already happened. Following the README on a fresh clone showed the gap: with permissioning on from the first start, the genesis owner could not send the one transaction the handover needs (`transferOwnership(timelock)`), and `scripts/deploy-governance.sh` failed.
- **Options:** (A) leave the genesis owner on the allowlist for good; (B) start without account permissioning and switch it on after the handover; (C) allow it until the handover is recorded, then regenerate the allowlist and restart the nodes.
- **Choice:** C. `scripts/gen-permissions.sh` includes `genesis-owner` unless `deployments/<network>.json` has `handover: "complete"`. `scripts/deploy-governance.sh` sets that as its last step, regenerates the file, restarts the four validators one at a time (`rolling_restart_nodes` in `scripts/lib/common.sh`: each must be healthy, have three peers and be importing blocks before the next is touched), and then checks that every node refuses a transaction from the genesis owner.
- **Consequences:** The end state is what M1 decided: a key with no remaining purpose cannot transact. The cost is about a minute of rolling restarts at the end of the governance deployment. Between the handover and the last restart the genesis owner can still send transactions, but it owns nothing: its calls to the validator contract already revert. A is simpler but leaves a spare key on the list; B would leave the network open to any sender during its most sensitive minutes.
- **Also fixed from the same run:** `scripts/check-network.sh` now waits up to two minutes for the four health checks before testing, so it no longer fails when run immediately after `docker compose up -d`.
- **How it was found:** `docker compose down -v`, a fresh recursive clone, and the README's steps in order. Earlier runs had always been on a network built up milestone by milestone.

## M0 follow-up: generated public files are not committed

- **Context:** `network/nodes/nodeN/key.pub`, `network/nodes/nodeN/address` and `network/static-nodes.json` were committed. They are derived from node private keys, which are git-ignored and exist only on the machine that generated them. A fresh clone therefore carried public keys nobody else can use, and running `scripts/gen-node-keys.sh` as the README says rewrote all eleven tracked files, leaving the working tree modified.
- **Choice:** stop tracking them and ignore them, like every other generated file (genesis, allowlists, keystores, deployment record). They are still in earlier commits; they are public values, so the history was not rewritten.
- **Consequences:** after following the README, `git status` is clean. A clone has no node identities until `scripts/gen-node-keys.sh` runs, which the README already lists as the first step.
