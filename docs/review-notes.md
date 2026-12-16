# Review notes

Written during build mode so I can learn and defend the code afterwards. One section per build step, newest last.

## Status

| Build step | State |
| --- | --- |
| 1. ValidatorSet | Done |
| 2. M2 identity registry, compliance, bond | Done |
| 3. M3 tokenised deposit | Done |
| 4. M4 DvP | Done |
| 5. M0 rest (genesis, network, Safe, timelock, node5, UPGRADING.md) | Done |
| 6. M1 permissioning | Done |
| 7. M6 invariants and faults | Done |
| 8. M5 Rust service | Done |
| 8b. Single-use order ids (fix after M5) | Done |
| 9. M7 threat model and write-up | Done |

---

## Step 1: ValidatorSet

### What was built

- `src/ValidatorSet.sol`: the QBFT validator contract Besu reads through `getValidators()`. Now complete: `addValidator`, `removeValidator`, two-step ownership (`transferOwnership`, `acceptOwnership`), no renounce, and the views `isValidator` and `validatorCount`.
- `test/ValidatorSet.t.sol`: 34 unit and fuzz tests.
- `test/invariant/ValidatorSet.invariant.t.sol`: a handler (`ValidatorSetHandler`) that makes random owner and non-owner calls, plus five invariants.

### Things to understand

1. **`acceptOwnership` checks for zero (`ValidatorSet.acceptOwnership`).** With no transfer pending, `pendingOwner` is `0`. A plain `msg.sender == pendingOwner` check would let a call from `address(0)` take ownership and set `owner` to zero, which freezes the validator set for ever. A unit test caught this during the build.
2. **`transferOwnership(address(0))` cancels a transfer and is not a renounce.** The owner stays the owner. Only `acceptOwnership` changes `owner`, and it can never be called successfully by `address(0)`. So `owner != 0` holds for ever (checked by `invariant_onlyOwnerChangesState`).
3. **`indexPlusOne` (`_indexPlusOne` mapping).** It stores index + 1 so that `0` means "not a validator". That gives O(1) `isValidator` and lets `removeValidator` find the slot to swap into. `invariant_indexPlusOneAgreesWithArray` checks both directions: every array entry points back at its position, and every removed address has slot `0`.
4. **The invariant handler only uses addresses from a pool.** The handler picks from 36 addresses plus `address(0)`. Random addresses would almost never collide, so the duplicate, at-maximum and remove paths would never run. `strangerCalls` hashes the state before and after a non-owner tries every mutator and flags any change.
5. **Tests seed storage instead of deploying.** `vm.etch` plus `vm.store`, with no constructor, is exactly how the genesis `alloc` will create the contract. `type(ValidatorSet).runtimeCode` does not compile if the contract has immutables, so the tests also guard the no-immutables rule.

### What would break if done differently

- Without the zero check in `acceptOwnership`, `owner` could become `0`. Then no validator could ever be added or removed, and the only recovery would be a network-wide genesis `transitions` override.
- With one-step ownership, a typo in the timelock address hands the set to an address that cannot act.
- With a plain index instead of index + 1, the validator at index 0 would look like a non-member, so it could be added twice (a duplicate in Besu's set) and could not be removed.
- If `getValidators()` could revert (for example from a loop with checks, or access control), every node would fail to compute the next validator set and the chain would halt.

### Interview questions

1. **Why two-step ownership, and why no renounce?**
   Model answer: ownership will move from a temporary genesis key to a timelock. With one step, a wrong address freezes the validator set for ever. With two steps, the new owner has to prove it can act by calling `acceptOwnership`, which for the timelock means a Safe-approved, delayed operation, so the whole governance path is exercised before the old key loses control. Renounce is removed because an ownerless validator set can never change, and the only way out would be a manual network-wide genesis override.
2. **How do you know your invariant tests can actually fail?**
   Model answer: I mutation-checked them. Deleting the line that clears a removed validator's `indexPlusOne` slot made `invariant_indexPlusOneAgreesWithArray` fail straight away. The handler also draws from a small address pool, so it actually reaches the duplicate, cap and floor paths, and the call table shows each handler function being hit tens of thousands of times.
3. **What does "only the owner changes state" mean, and how is it tested?**
   Model answer: no call from a non-owner can change `owner`, `pendingOwner` or the validator array, with one legitimate exception: the pending owner accepting. The handler's `strangerCalls` makes a random non-owner call every mutator and compares a hash of the full state before and after. The invariant also checks that the real `owner` and `pendingOwner` always equal the handler's ghost copies, which change only on a successful accept or nomination.

---

## Step 2 (M2): identity registry, compliance and bond token

### What was built

- `src/access/TwoStepOwned.sol` and `src/access/AgentRole.sol`: the shared authority model. One owner (governance), who appoints and dismisses agents (operational keys).
- `src/bond/IdentityRegistry.sol`: per-wallet KYC record (`registered`, `country`, `expiry`), written by KYC agents. `isVerified` is the question the token asks.
- `src/bond/Compliance.sol`: offering rules in a view-only `canTransfer`: blocked countries and a per-wallet holding limit.
- `src/bond/BondToken.sol`: ERC-20 from scratch, with the ERC-3643 transfer rule, pause, wallet freeze, `mint`, `burn` and `forcedTransfer`.
- Tests: `test/access/Access.t.sol`, `test/bond/*.t.sol` (57 unit and fuzz tests) and `test/invariant/BondToken.invariant.t.sol` (4 invariants).

### Things to understand

1. **The transfer rule lives in one place: `BondToken._checkedTransfer`.** Both `transfer` and `transferFrom` go through it. Order: paused, sender frozen, receiver frozen, `identityRegistry.isVerified(to)`, `compliance.canTransfer(from, to, value)`, then `_move`. If someone adds a new transfer path that calls `_move` directly, it skips every check.
2. **Only the receiver's identity is checked.** This follows the ERC-3643 specification. The standard protects who can *hold* the bond. A holder whose KYC lapsed can still sell to a verified investor (`test_transfer_senderWithoutIdentityCanExit`). To stop a holder moving at all, an agent freezes the wallet.
3. **`transferFrom` checks `from` and `to`, never the caller.** The spender never holds the bond, so it needs no identity. This is what lets the DvP contract settle the bond leg without being registered as an investor.
4. **`forcedTransfer` vs `burn` (`BondToken.forcedTransfer`, `BondToken.burn`).** A forced transfer skips pause, freezes and compliance, but still requires a verified receiver, so even an agent cannot put bonds in an unverified wallet. A burn skips everything, because it only removes bonds.
5. **`isVerified` is evaluated at call time (`IdentityRegistry.isVerified`).** `block.timestamp < expiry`, with expiry exclusive. Nothing is cached in the token, so a verification that expires between trade and settlement makes settlement fail. `Compliance.canTransfer` fails closed: it returns false until `bindToken` is called.

### What would break if done differently

- If the token cached "verified" at registration time, revoking or expiring an investor would not stop them receiving bonds.
- If `canTransfer` reverted instead of returning false, callers could not tell a rule rejection from a bug, and the token's `ComplianceRejected` error would never be seen.
- If `maxBalance` were checked as `balance + amount > max`, a huge `amount` would overflow and revert inside a view. It is written as `amount > max || balance > max - amount`, which cannot overflow.
- If `transferFrom` checked the spender's identity, the DvP contract would have to be registered as an "investor", which weakens the meaning of the registry.
- If the owner were also an agent by default, the governance key would be used for daily operations, and the separation between the two levels would be lost.

### How this differs from the reference implementation (T-REX 4.1.3)

| Reference | Here | Why |
| --- | --- | --- |
| ONCHAINID claims checked against trusted-issuer and claim-topic registries | An agent writes a record per wallet | Same rule at the token (`isVerified(to)`), far less code. Trust moves to the agent key. |
| Identity per investor, many wallets | Identity per wallet | Simpler. Cost: no `recoveryAddress`, holding limit is per wallet. |
| Modular compliance with `transferred`/`created`/`destroyed` hooks | One contract, two stateless rules | No stateful rules (holder caps, daily limits). |
| Partial freezes, batch functions | Whole-wallet freeze only | Not needed for DvP. |
| Upgradeable proxies | Not upgradeable | Registry and compliance can be swapped with `setIdentityRegistry` / `setCompliance`. |
| Revert strings | Custom errors | Project convention; cheaper, and tests can match exact errors. |

### Interview questions

1. **What does ERC-3643 add to ERC-20, in one sentence, and where is that in your code?**
   Model answer: a transfer succeeds only if the receiver is a verified investor and the offering rules allow it, and the issuer keeps control through agents who can pause, freeze, mint, burn and force a transfer. In my code that is `BondToken._checkedTransfer`, which asks `IdentityRegistry.isVerified(to)` and `Compliance.canTransfer(from, to, value)` before moving balances.
2. **Your transfer does not check the sender's identity. Is that a bug?**
   Model answer: no, it is what the standard specifies. The rule protects who may hold the security, and the sender was verified when they received it. Checking the sender would trap investors whose KYC lapsed, with no way to exit. When a holder must be stopped, for example for sanctions, the agent freezes the wallet, and that blocks both sending and receiving.
3. **What can a compromised agent key do, and what limits the damage?**
   Model answer: a token agent can mint, burn, freeze, pause and force-transfer, so it can take any holder's bonds, but only to a wallet the registry verifies. A KYC agent can verify any wallet. Governance, which is a separate key behind a Safe and timelock, can dismiss the agent with `removeAgent`, and every action emits an event. I did not build per-agent permissions or limits, and I list that as a known limitation.

---

## Step 3 (M3): tokenised deposit

### What was built

- `src/cash/TokenisedDeposit.sol`: ERC-20 from scratch with an allowlist. Issuers (the agents of `AgentRole`) approve accounts, mint and burn. Two decimals, so amounts are in pence.
- `test/cash/TokenisedDeposit.t.sol` (23 tests) and `test/invariant/TokenisedDeposit.invariant.t.sol` (4 invariants).

### Things to understand

1. **Both sides of a transfer must be approved (`TokenisedDeposit._transfer`).** The bond checks only the receiver. The cash token checks sender and receiver, because it is the bank's liability to its own customers.
2. **The spender is not checked (`transferFrom`).** The DvP contract moves cash from buyer to seller without holding it, so it does not need to be a bank customer.
3. **Issuers are replaceable agents.** Nothing is tied to one issuer key. `test_issuerKeyLost_governanceAppointsReplacement` and `test_issuerKeyStolen_dismissedIssuerIsPowerlessAndMintIsReversible` show both recovery paths.
4. **`burn` works on any account, approved or not.** That is how an off-boarded customer's balance is paid out and removed, and how a fraudulent mint is reversed.
5. **Supply invariant.** `totalSupply` equals minted minus burned and equals the sum of balances (`invariant_supplyIsConservedAndEqualsSumOfBalances`). M6 reuses this across the DvP contract.

### What would break if done differently

- If the issuer were also the owner, losing that one key would freeze minting, burning and onboarding for ever.
- If `mint` did not check the allowlist, cash could be created in an account that can never move it.
- If the spender had to be approved, the DvP contract would have to be onboarded as a bank customer, and the allowlist would no longer mean "customers".
- If only the receiver were checked, an off-boarded account could still pay others.

### Interview questions

1. **What happens if the issuer key is lost? And if it is stolen?**
   Model answer: lost: governance removes the old issuer and appoints a new one, and nothing else changes, because no state is tied to the key. Stolen: the thief can approve accounts and mint without limit until governance dismisses the key. After that a new issuer can off-board the thief's accounts and burn the fake balance. What cannot be undone is cash the thief already spent with honest parties. There is no mint cap or rate limit, which I list as a limitation.
2. **Why does the cash token check the sender when the bond token does not?**
   Model answer: they protect different things. The bond rule is about who may hold a security, and a holder must always be able to exit. The deposit is a bank's liability to known customers, so an off-boarded account should not be able to pay or be paid. Its balance is settled off-chain and burned.
3. **How is this different from a stablecoin like USDC?**
   Model answer: USDC is a bearer-style token with a blocklist: anyone can hold it unless blocked. This is an allowlist: nobody can hold it unless approved. It models a commercial bank deposit, a claim on one bank by its own customers, so it is not fungible with another bank's token.

---

## Step 4 (M4): DvP contract

### What was built

- `src/dvp/DvP.sol`: the settlement contract. States: `None`, `Proposed`, `Affirmed`, `Settled`, `Cancelled`, `Expired`. Functions: `propose`, `affirm`, `settle`, `cancel`, `expire`, and the views `getInstruction` and `stateOf`.
- `test/dvp/DvP.t.sol`: 26 lifecycle and access tests.
- `test/dvp/DvP.failures.t.sol`: 30 named failure tests, grouped by the M4 cases: `test_expiry_*`, `test_insufficientCash_*`, `test_complianceAtSettlement_*`, `test_doubleSettlement_*`, `test_cancelAfterAffirming_*`, plus `test_tokenReturnsFalse_*`.
- `test/invariant/DvP.invariant.t.sol`: 5 invariants over random lifecycles with disturbances.

### The state machine

```
None --propose--> Proposed --both affirm--> Affirmed --settle--> Settled
                     |                         |
                     +--cancel--> Cancelled <--+
                     +--expire--> Expired   <--+
```

`Settled`, `Cancelled` and `Expired` are final. An id can never be reused.

### Things to understand

1. **Atomicity comes from one transaction, not from clever code (`DvP.settle`).** `settle` calls `bond.transferFrom` and then `cash.transferFrom`. If the cash leg fails, the `revert` undoes everything in the transaction, including the bond leg that already ran and the `Settled` state write. `test_insufficientCash_settleRevertsAndBondLegIsRolledBack` shows this.
2. **No escrow.** The contract never holds bonds or cash. Parties approve it, and it pulls at settlement. That is why it needs no identity and no bank approval (`test_settle_dvpContractNeedsNoIdentityOrAllowlistEntry`), and why cancel and expiry have nothing to refund. The cost: nothing is reserved, so a party can affirm and then fail to deliver.
3. **Compliance is checked at settlement time, by the tokens.** DvP has no compliance logic. The bond's `_checkedTransfer` and the cash token's `_transfer` run inside `settle`, against the state at that moment. If the buyer's KYC lapsed after affirming, the bond leg reverts with `NotVerified`, wrapped as `BondLegFailed(id, reason)`.
4. **State is written before the token calls.** `ins.state = State.Settled` comes before either `transferFrom`. A second or re-entrant `settle` hits `WrongState` (`test_doubleSettlement_reentrantSettleFromTokenReverts`). On failure the revert restores `Affirmed`, so the instruction can be retried.
5. **Expiry needs no transaction.** `affirm` and `settle` check `block.timestamp >= expiry` themselves. `expire()` only records the fact. `stateOf()` reports the effective state; `getInstruction().state` reports the stored one.

Also know: the id is chosen by the proposer and unique for ever (`InstructionExists`), which is what makes the off-chain service's retries safe. Operators can only propose.

### What would break if done differently

- If the legs were two separate transactions, a failure between them would leave the buyer with bonds and the seller without cash. That is principal risk, the thing DvP exists to remove.
- If a leg failure were caught and recorded as a `Failed` state without reverting, the bond leg that already succeeded would stay moved.
- If `Settled` were written after the token calls, a token that calls back into `settle` could move the legs twice.
- If the tokens' `transferFrom` checked the spender, the DvP contract would need to be a verified investor and a bank customer.
- If ids could be reused after cancel or expiry, a retried `propose` from the service could bring back a trade the parties had withdrawn from.
- If only `expire()` enforced expiry, an instruction would stay settleable until someone bothered to call it.

### How the invariants work

The handler (`DvPHandler`) never transfers, mints or burns, so the only way balances can change is through `settle`. On each successful settle it adds the instruction's amounts to its own ledger. `invariant_bothLegsMoveTogetherOrNotAtAll` compares every party's real bond and cash balance with that ledger. A leg that moved alone, or anything that moved without a successful settle, shows up as a mismatch. I mutation-checked it: swallowing the cash-leg failure makes it fail, and removing the expiry check makes `invariant_expiredInstructionNeverSettles` fail.

### Interview questions

1. **How do you guarantee both legs settle or neither does?**
   Model answer: both transfers happen inside one EVM transaction, in `DvP.settle`. A transaction either commits all its state changes or none. If either `transferFrom` fails I revert, so the other leg and the state change are undone. I did not need escrow or hash locks, because both tokens are on the same chain. I test it with a case where the bond leg succeeds and the cash leg fails, and with an invariant that compares balances against a ledger of settled instructions.
2. **Why no escrow? What do you give up?**
   Model answer: with escrow the contract would hold regulated assets, so it would need an identity in the registry and a bank approval, and I would need refund paths for cancel and expiry. With allowances the contract holds nothing and the tokens check compliance against the real buyer and seller at settlement. What I give up is certainty of delivery: a party can affirm and then spend the balance or remove the allowance, so settlement can fail. Affirmation is consent, not a reservation. For guaranteed delivery I would add escrow or balance locking in the tokens.
3. **What stops a settlement happening twice?**
   Model answer: three things. The state check, `Affirmed` only, with `Settled` written before any external call, so a second or re-entrant call reverts with `WrongState`. Ids that can never be reused, so the same trade cannot be proposed again. And off-chain the service derives the id from the matched orders, so a restart that resubmits lands on the same id. An invariant checks that no id ever settles more than once.

---

## Step 5 (M0, rest): genesis, network, Safe, timelock, handover, fifth validator

### What was built

- `scripts/gen-governance-keys.sh`: genesis owner, three Safe owners and deployer, as encrypted keystores.
- `scripts/gen-genesis.sh`: writes `network/genesis.json` from the compiled `ValidatorSet` and its storage layout.
- `scripts/check-network.sh`: 45 first-start checks (health, chain ID, peers, discovery off, key permissions, genesis hash, block production, validator contract state, EVM target).
- `scripts/fetch-safe-artifacts.sh` and `scripts/deploy-governance.sh`: verified Safe v1.5.0, a 2-of-3 Safe, the `TimelockController` (`script/DeployTimelock.s.sol`), and the ownership handover.
- `scripts/integration-validator5.sh`: starts node5, adds it as a validator through Safe and timelock, checks it proposes a block, removes it.
- `scripts/deploy-probe.sh` with `script/DeployProbe.s.sol`: the test-contract deployment with read-back checks.
- `test/governance/TimelockValidatorSet.t.sol`: 23 tests with the real OpenZeppelin timelock owning `ValidatorSet`.
- `UPGRADING.md`, `network/config/local.json`, the `node5` service in `compose.yaml`.

### How to run it

```sh
scripts/gen-node-keys.sh && scripts/gen-static-nodes.sh   # once
scripts/gen-governance-keys.sh                            # once
scripts/gen-genesis.sh
docker compose up -d
scripts/check-network.sh
scripts/deploy-governance.sh        # about 90 s: includes the 60 s timelock delay
scripts/integration-validator5.sh   # about 3 min: two timelock delays
```

To start again from an empty chain: `docker compose --profile node5 down -v`, then from `gen-genesis.sh`.

### Things to understand

1. **Why 4 validators tolerate 1 fault.** QBFT needs more than two thirds of validators to agree: with n = 3f + 1, the quorum is 2f + 1. For n = 4 that is 3, so one node can be down or lying. For n = 5 the quorum is 4, so still only one fault. That is why the fifth node must be synced *before* it is added (`require_node5_synced` in `scripts/integration-validator5.sh`): from the next block it counts towards the quorum whether or not it is online.
2. **The validator contract has no constructor run (`scripts/gen-genesis.sh`).** Genesis holds its runtime bytecode and its storage directly. The script computes slots from the compiler's storage layout: the owner in its slot, the array length in the array's slot, element `i` at `keccak256(slot) + i`, and `indexPlusOne[v]` at `keccak256(abi.encode(v, slot))`. An `immutable` would be zero, because immutables are written into the code by the constructor, so the script refuses any.
3. **The governance path (`scripts/deploy-governance.sh`).** Safe (2 of 3 signatures) calls `timelock.schedule(...)`. After the delay, anyone calls `timelock.execute(...)` with exactly the same target, calldata, predecessor and salt. The operation id is the hash of those, so changed calldata is a different, unscheduled operation.
4. **The handover proves the path before the old key loses power.** The genesis owner only *nominates* the timelock. The timelock becomes owner by executing `acceptOwnership()`, which had to be scheduled by the Safe and wait out the delay. If any part of Safe → timelock → contract were broken, ownership would stay with the genesis owner.
5. **Safe is deployed, not compiled.** The bytecode comes from Safe's published npm package, pinned by sha512, and its hash must equal the `codeHash` in `safe-deployments` both before and after deployment.

Also know: free gas (`zeroBaseFee` plus `--min-gas-price=0`), discovery off with static peers, and that Osaka at genesis was confirmed by running it, because the docs do not show it for QBFT.

### What would break if done differently

- Hand-written storage slots would silently break if a state variable were added or reordered: Besu would read an empty or wrong validator list at block 0 and the chain would never start.
- If `getValidators()` returned a duplicate, Besu would not deduplicate it; the quorum maths would be wrong.
- Adding the fifth validator before its node is synced leaves 4 of 5 online with a quorum of 4: one more failure halts the chain.
- A one-step ownership transfer to a mistyped timelock address would freeze the validator set for ever.
- Compiling Safe ourselves would give different bytecode, and there would be nothing published to compare it with.
- Changing the image in `compose.yaml` and running `up -d` restarts all four validators at once and halts the chain (see `UPGRADING.md`).

### Interview questions

1. **Why does a 4-validator QBFT network tolerate one faulty node, and what changes with 5?**
   Model answer: BFT consensus needs n >= 3f + 1 validators to tolerate f Byzantine faults, and a quorum of 2f + 1. With 4, f is 1 and the quorum is 3. With 5, the quorum rises to 4, so f is still 1; you need 7 to tolerate 2. Adding a fifth validator adds no fault tolerance and, if that node is offline, uses up the one fault the network had. So my script proves node5 is synced before the add executes.
2. **How do you add a validator, and what stops one compromised key from doing it?**
   Model answer: validators are read from a contract, `ValidatorSet`, owned by a timelock. A 2-of-3 Safe is the only account that can schedule a timelock operation, so one key is not enough; my deployment script shows a one-signature transaction is rejected with Safe's GS020. After the delay anyone can execute, but only the exact call that was scheduled. The Safe can cancel during the delay. Locally the delay is 60 seconds; in production I would use 24 to 48 hours.
3. **Why put the validator contract in genesis, and what does that cost you?**
   Model answer: Besu needs the validator set to produce block 1, so the contract must exist at block 0; it cannot be deployed by a transaction. The cost is that no constructor runs. I write the storage directly, generated from the compiler's storage layout, and I cannot use immutables. The contract's metadata hash is part of the bytecode, so any source change gives a different genesis hash, which means a new chain. I accepted that for a local network because the bytecode then identifies its exact source.

---

## Step 6 (M1): node and account permissioning

### What was built

- `scripts/gen-permissions.sh`: writes `network/permissions_config.toml` with the node allowlist (enodes of node1 to node5) and the account allowlist (every local key except `outsider` and `genesis-owner`).
- `compose.yaml`: both permissioning flags on for every node; the entrypoint copies the allowlist into the node's data directory at start.
- `scripts/gen-governance-keys.sh`: now also creates the application role keys (`kyc-agent`, `token-agent`, `issuer`, `operator`), the demo participants (`seller`, `buyer`) and `outsider`.
- `scripts/test-permissioning.sh`: six live tests. `script/permissioning/Eip7702Demo.sol`: two tiny contracts for the EIP-7702 test.

### Things to understand

1. **Only file-based permissioning exists now.** Besu 26.11 has no onchain permissioning. The allowlist is a TOML file each node reads at startup. There is no shared, on-chain source of truth: every operator must deploy the same file.
2. **Account permissioning is a transaction-pool rule, not a consensus rule.** A node checks the sender when it receives a transaction and when it builds a block. It does not check blocks made by other validators. So it holds only if every validator enforces the same list.
3. **It checks the sender only.** `scripts/test-permissioning.sh` step 6 shows an unlisted account acting as `msg.sender` through EIP-7702, with an allowlisted account paying to send the transaction. Sender permissioning is not an access-control list for contracts.
4. **So the real access control is in the contracts.** The identity registry, the cash allowlist, `onlyAgent`, `onlyOwner` and the DvP party checks all test addresses inside the EVM, where every validator enforces them as part of consensus. Network permissioning is the outer fence; the contracts are the lock.
5. **Why the allowlist is copied, not mounted (`compose.yaml` entrypoint).** Besu will not start unless it can write the file. Mounting it read-write into four containers would let any node change the shared file, so each node gets its own copy.

### What would break if done differently

- If the tokens relied on "only allowlisted accounts can transact" instead of their own checks, the EIP-7702 path would let an unlisted account hold or move them.
- If node5 were not on the node allowlist, the fifth-validator run would fail: the validators would refuse its connection.
- If validators had different account lists, a transaction could be accepted by one proposer and ignored by the others, so it would be mined only when that validator proposes.
- With a read-only mount, Besu exits at startup with `ERROR_ALLOWLIST_PERSIST_FAIL`.

### Interview questions

1. **Your network is permissioned. Does that mean only approved accounts can use your contracts?**
   Model answer: no, and I tested it. Besu's account permissioning checks the sender of a transaction at the transaction pool. With EIP-7702, an unlisted account can sign an authorization, an allowlisted account sponsors it, and the unlisted account then acts as `msg.sender`. Also, validators do not re-check other validators' blocks. So I treat network permissioning as a first filter and put the real rules in the contracts: the identity registry, the cash allowlist and role checks, which run in consensus on every node.
2. **Why file-based permissioning, and what is its main weakness?**
   Model answer: it is the only mode Besu 26.11 still ships; onchain permissioning is gone. The weakness is that the list is a local file read at startup. There is no single source of truth and no atomic update: changing it means editing a file on every node and restarting them one by one, and during that window nodes disagree. A production network would need tooling to distribute and audit the file, or a plugin.
3. **How did you prove an unapproved node cannot join?**
   Model answer: I start a node with a fresh key but everything else right: same image, same genesis, an IP inside the allowed subnet and the same static-nodes file, so it dials all four validators. After 45 seconds it has 0 peers and is still at block 0 while the real chain is far ahead, and the validators still have exactly 3 peers each. As a control, node5, whose enode is on the list, connects to all four. Without the control, a node failing to peer could just be a broken test.

---

### Added later: the genesis owner's place on the allowlist

A clean run of the README showed that the genesis owner must be able to send one transaction (the nomination in the handover) while account permissioning is already on. `scripts/gen-permissions.sh` now keeps it on the allowlist until `scripts/deploy-governance.sh` records the handover; that script then regenerates the allowlist, restarts the validators one at a time (`rolling_restart_nodes`), and checks every node refuses the key. Be ready to explain why the restart is rolling: two validators down at once would halt the chain.

---

## Step 7 (M6): system invariants and network faults

### What was built

- `test/invariant/System.invariant.t.sol`: `SystemHandler` plus six invariants across `BondToken`, `TokenisedDeposit` and `DvP`.
- `scripts/fault-validators.sh`: stops one validator, then two, then restores them, with checks at each stage.

Invariant suites in the repo: `ValidatorSet` (5), `BondToken` (4), `TokenisedDeposit` (4), `DvP` (5), `System` (6). Run the fast profile with `forge test` and the deep one with `FOUNDRY_PROFILE=deep forge test`.

### Things to understand

1. **What an invariant test is.** Foundry calls random handler functions in random order (a "campaign"), and after every call checks each `invariant_*` function. A unit test checks one path I thought of; an invariant test checks a property over paths I did not think of.
2. **The handler decides the quality of the test (`SystemHandler`).** It bounds inputs so calls usually make sense, picks parties from a small pool so interactions collide, and has `tradeThrough`, which runs a whole trade in one action. Without that, random calls almost never line up propose, two affirms and a settle. The `afterInvariant` log prints how many settlements happened.
3. **Per-call atomicity check (`SystemHandler.settle`).** Balances and supplies are snapshotted before and after each `settle`. Success must move exactly `bondAmount` and `cashAmount` between the two parties and nothing else. Failure must change nothing.
4. **Halt versus fork.** With 2 of 4 validators there is no quorum of 3, so no block can be finalised. The surviving nodes keep answering RPC and agree on the same head. QBFT has immediate finality: it stops rather than produce two competing chains. That is the right failure for settlement.
5. **Recovery time grows with halt time.** Round timeouts double (4 s, 8 s, 16 s …). After a 40 s halt the chain came back in 67 s. After a 10 minute halt it took about 9 minutes, because the returning nodes had to reach the same round as the survivors.

### What would break if done differently

- With an unbounded handler (random addresses and amounts), nearly every call would revert and the invariants would pass without testing anything.
- Checking only "supply is conserved" would miss a one-leg settlement: moving bonds without cash does not change either supply.
- With 3 validators instead of 4, the quorum is still 3, so a single failure halts the chain: 3 nodes tolerate zero faults.
- If the fault script waited for a fixed time instead of polling for a new block, it would be flaky, because recovery time depends on which round the nodes were in.

### Interview questions

1. **Which invariants did you test, and how do you know the tests are not vacuous?**
   Model answer: supply of each token equals minted minus burned and equals the sum of balances; no settlement moves one leg without the other; an expired instruction never settles; nothing settles twice; the DvP contract never holds assets. To show they can fail, I broke the contracts on purpose, for example swallowing the cash-leg failure or deleting the expiry check, and confirmed the matching invariant failed. I also log how many settlements each campaign reached, because my first handler almost never settled anything: the fuzzer favours values like 0, and my "break things" branch was `roll % 4 == 0`.
2. **What happens to in-flight settlements if two validators go down?**
   Model answer: the chain halts. There is no fork and nothing is rolled back, because QBFT finality is immediate. Transactions already submitted wait in the pool and are mined after recovery; I tested that. The business risk is time: instructions can pass their expiry during the halt and then cannot settle, so parties would need to re-instruct. Recovery is automatic once three validators are back, but it is not instant.
3. **Why did recovery take 9 minutes in one of your runs?**
   Model answer: QBFT doubles the round timeout each time a round fails. During a 10 minute halt the two surviving validators reached round 8, with a 1024 second timer. The validators I restarted began at round 0 and had missed the survivors' round-change messages, so they climbed through the rounds on their own timers until three nodes were in the same round. Shorter halts recover faster: after 40 seconds it took 67 seconds. In operations I would alert on round changes early and consider restarting all validators together after a long halt.

---

## Step 8 (M5): Rust settlement service

### What was built

- `service/`: a Rust binary, `settlement-service`, using `alloy` 2.8.
  - `src/orders.rs`: order format, `match_orders`, `trade_id`.
  - `src/reconcile.rs`: the `Ledger` trait, `next_action`, and the loop `run`.
  - `src/chain.rs`: `DvpClient`, the real `Ledger` over the DvP contract.
  - `src/retry.rs`: `with_backoff`. `src/error.rs`: `ServiceError` (`thiserror`).
- `script/DeploySystem.s.sol` and `scripts/deploy-system.sh`: deploy the bond, cash and DvP contracts to the live network, owned by the timelock, and onboard a demo seller and buyer.
- `scripts/demo-settlement.sh`: the live proof. Run it with the network up.
- Rust unit tests (`cargo test` in `service/`; 23 at this commit, 35 after Step 8b), `cargo clippy --all-targets -- -D warnings` clean.

### Things to understand

1. **The chain is the service's only memory (`reconcile::run`, `reconcile::next_action`).** There is no database. For each trade the service reads `stateOf(id)` and does the one thing that state calls for. A restart cannot resume from a stale record because there is no record.
2. **Idempotency has three layers.** The contract (`DvP.settle` reverts unless `Affirmed`; an id is proposed once ever), deterministic ids (`orders::trade_id`), and the loop only sending `settle` when the chain says `Affirmed`. The first is the guarantee. The other two mean a rerun usually sends nothing instead of relying on a revert.
3. **A write that fails or goes unanswered is not resent (`reconcile::step`).** The transaction may have been mined even though the response was lost. The loop logs the error and reads the state again on the next pass. Only reads go through `with_backoff`.
4. **The service cannot affirm.** It holds the operator key only. The parties' on-chain `affirm` is the consent; the orders file is unauthenticated input.
5. **The terms check (`reconcile::step`, `ServiceError::TermsMismatch`).** Before acting on an existing instruction the service compares seller, buyer and both amounts with its own match. Ids are predictable, so someone else could have put an instruction there first.

### What would break if done differently

- With a local "settled" file as the source of truth, a crash between sending the transaction and writing the file would make the next run send again. The contract would still reject it, but the service's own view would be wrong.
- With random ids (a UUID per run), a restart before affirmation would propose the same trade again under a new id, and the parties could affirm and settle both.
- If the loop resent `settle` on a transport error, it would send duplicates whenever a response was lost. They would revert, but on a chain with gas costs that is money, and it hides real failures in noise.
- Without a separator in the id preimage, sell `ab` with buy `c` and sell `a` with buy `bc` would share an id.
- Retrying a revert would loop forever on something that will never succeed.

### Interview questions

1. **Your service crashes right after sending `settle`. What happens on restart?**
   Model answer: it matches the same orders, derives the same trade id, and reads the state from the contract. If the transaction was mined, the state is `Settled` and the service sends nothing. If it was not, the state is still `Affirmed` and it sends `settle` again. If both transactions somehow reached the chain, the second reverts with `WrongState`, because `settle` moves the instruction to `Settled` before touching tokens. I tested this with a fake ledger that applies the write and then drops the response, and live by running the service three times and checking the operator's nonce did not change on the third run.
2. **Why no database?**
   Model answer: every fact the service needs is already on-chain, and the chain is the one place that cannot disagree with itself. A database would be a second source of truth to keep consistent across crashes. The cost is that matching must be deterministic from its inputs, and my orders file must be append-only: if earlier orders are edited, pairs can re-match under new ids. A production version would persist fills or consume an append-only order log.
3. **What can an attacker do with the service's key?**
   Model answer: propose instructions. That is spam. They cannot affirm for a party, so nothing settles without both parties' own transactions, and `settle` is open to anyone already. They could also occupy the id of an expected trade with wrong terms; the service detects that and refuses to act, so the damage is a blocked trade. Compare that with a design where the service holds custody or can affirm: then the key would be worth the whole book.

---

## Step 8b: single-use order ids (fix after M5)

### What was built

A fix for a limitation in the first version of the service: if the orders file was reordered or edited between runs, an order that had already traded could be matched again under a new instruction id.

- `src/dvp/DvP.sol`: `propose` takes `sellOrderId` and `buyOrderId`. `instructionOfOrder` records the instruction each order was used for, and `_consumeOrder` reverts with `OrderAlreadyUsed` on a second use. The record is never cleared.
- `service/src/orders.rs`: `order_id` hashes the order's side, account, quantity, price and a 32-byte nonce. `trade_id` hashes the two order ids. `match_orders` sorts by price and id, so file position no longer matters, and fills orders whole.
- `service/src/reconcile.rs`: `plan` reads from the contract which orders are used before matching.
- Tests: nine `test_orderReuse_*` tests and `invariant_noOrderBacksTwoInstructions` (Solidity); 35 Rust tests including a seeded reorder-and-edit campaign; run 4 of `scripts/demo-settlement.sh`.

Where this section disagrees with Step 8 above (named order ids, partial fills, "append-only"), this section is current.

### Things to understand

1. **Idempotent per pair is not idempotent per order.** The first design could never create the same *instruction* twice. It could create two different instructions that both used the same order. The bug was in what the id stood for.
2. **The guard is in the contract (`DvP._consumeOrder`).** The service's `plan` is a courtesy that avoids sending transactions that would revert. If the service were wrong, or replaced by a hostile proposer, the contract would still refuse.
3. **The id commits to the contents (`orders::order_id`).** There is no name to keep stable and no position to depend on. Same contents and nonce: same order. Any change: a different order. The nonce is what lets a trader place the same terms twice on purpose.
4. **Spent means spent.** `instructionOfOrder` is not cleared on cancel or expiry. That costs convenience (the party must place a new order) and buys a rule with no exceptions to reason about.
5. **What it does not do.** Orders are unsigned and the contract does not check what an id commits to. It guarantees an id is used once. It does not know who placed the order, and it cannot tell that an edited order was "meant" to be the old one. The precise risk: only an operator or a party may propose, and only the operator knows everyone's unspent order ids, so a compromised operator can burn orders through proposals that nobody affirms and that expire. It cannot steal, because `settle` needs both parties' own `affirm`. The fix is EIP-712 signed orders (`docs/threat-model.md`, "Unsigned orders").

### What would break if done differently

- Clearing the record when an instruction is cancelled would let a proposer cycle an order through cancel and re-propose forever, and "used once" would become "used once at a time", which needs a proof about every state transition.
- Keeping fills in a service database protects only against that service, and is wrong after a restore from backup.
- Leaving the nonce out would make two identical orders from the same trader the same order, so the second could never trade.
- Hashing variable-length fields without fixed widths or separators would let two different orders share a preimage.
- Matching in file order would still be safe with the contract guard, but a rerun on a reordered file would plan different trades and waste a run discovering they are spent.

### Interview questions

1. **You said the service was idempotent. Then you found it could fill an order twice. What was wrong?**
   Model answer: the idempotency key was the pair of orders, not the order. A restart with the same file always produced the same pairs and the same instruction ids, so my tests passed. But if the file changed between runs, a settled order could be paired with a different counter-order and get a fresh id. I fixed it at the layer that can enforce it: the contract now records every order id it has seen and refuses a second instruction for it. Then I made order ids a hash of the order's contents and a nonce, so there is nothing positional left, and made the service read used orders from the chain before matching.
2. **Why enforce it in the contract and not in the service?**
   Model answer: the service is one client. A party can propose directly, a second operator could be appointed, and the service itself can have bugs or be restored from an old state. A rule that must hold against all of those belongs where every proposal passes. It also fits the design: the service has no database, so the chain is the only place a fill record could live without creating a second source of truth.
3. **What did you give up?**
   Model answer: partial fills, and reuse of an order after a cancelled trade. To keep partial fills the contract would have to track filled quantity against the order's size, and to know the size it must verify the order itself, which means signed orders checked on-chain. That is the right next step for a real venue, and it would also fix the remaining gap that a compromised operator can burn orders in proposals nobody affirms. For this project I took the rule that needs one mapping and no trust in the proposer.

---

## Step 9 (M7): threat model and write-up

### What was built

- `docs/threat-model.md`: a STRIDE table for each of four scenarios (compromised validator, compromised issuer key, compromised settlement service, malicious participant), a governance section, and eleven residual risks in order of seriousness. Each control is marked **tested** (with the test or script name) or **by design**.
- `README.md`: the project write-up: problem, design, rejected alternatives, testing, known limitations, how to run it.
- `docs/threat-model-notes.md` is kept as the raw notes the model was built from.

### Things to understand

1. **STRIDE is six questions asked of each attacker.** Spoofing (pretend to be someone), Tampering (change something), Repudiation (deny having done it), Information disclosure (read what they should not), Denial of service (stop it working), Elevation of privilege (gain powers they were not given). The value is in being forced to answer all six, including the dull ones.
2. **The key hierarchy decides the blast radius.** Operator key: spam only. Validator key: delay and censorship in its own blocks. KYC or bond agent: serious, but each is limited without the other. Cash issuer: unlimited minting. Two Safe owners: everything. Be able to rank them and say why.
3. **Principal risk versus settlement risk.** The design removes principal risk (losing the asset) completely: `DvP.settle` moves both legs or reverts. It does not remove settlement risk (the trade not happening): with no escrow a party can walk away after affirming.
4. **One fault, not two.** Four QBFT validators tolerate one faulty validator. Two offline halt the chain; two malicious can break safety. The threat model says so instead of claiming "Byzantine fault tolerant" without a number.
5. **The timelock cuts both ways.** It gives time to stop a bad governance action, and it delays the response to a stolen agent key by the same amount. The honest answer for production is a narrow fast path, such as a guardian that can only pause.

### What would break if done differently

- If the service could affirm, or held custody, a stolen service key would be worth the whole order book instead of spam.
- If KYC and bond-agent powers were one key, that key alone could verify a wallet and force-transfer every bond into it.
- If asset safety relied on the account allowlist, the EIP-7702 finding and the "not re-checked on imported blocks" gap would be asset-loss bugs. They are not, because every contract checks `msg.sender`, the registry and its own allowlist itself.
- A threat model that lists only mitigations reads as a sales document. The residual-risk list is what makes it credible.

### Interview questions

1. **What is the worst single key to lose in your system, and what would you change?**
   Model answer: the cash issuer. It can approve any account and mint without limit, and cash it mints can buy bonds in settlements that are final. Governance can dismiss it, but only after the timelock delay. I would split the role (allowlist, mint and burn as separate keys), add a per-period mint cap enforced in the contract, require a second approval above a threshold, and add a guardian that can pause minting immediately but do nothing else.
2. **One of your four validators is compromised. Walk me through what the attacker can and cannot do.**
   Model answer: they cannot finalise a block alone, forge state, or fork the chain, because a block needs three of four signatures and honest validators re-execute every block. They can read everything. On their proposer turn they can withhold a block, leave transactions out, order their own first, and nudge the timestamp by a few seconds, which matters only for an instruction right at its expiry. They can also include transactions from senders that are not on the allowlist, because Besu does not re-check permissioning on imported blocks. And they have used up the fault budget: one more failure halts the chain. The response is to add a replacement validator and then remove the compromised one through the Safe and timelock, in that order, because the contract will not go below four.
3. **Your design has no escrow. Defend that.**
   Model answer: escrow would guarantee delivery once both sides have deposited, which my design does not. But the contract would have to hold bonds and cash, so it would need to be a verified investor and a bank customer, assets would be locked from affirmation to settlement, and cancel and expiry would each need a refund path where funds could get stuck. With allowances the contract never holds anything, compliance is checked against the real buyer at the moment of settlement, and the worst a dishonest party can do is make the trade fail. For a market that needs guaranteed delivery I would add escrow or a penalty for failing after affirming; for this project I chose the smaller attack surface and said so in the limitations.
