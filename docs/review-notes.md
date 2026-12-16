# Review notes

Written during build mode so I can learn and defend the code afterwards. One section per build step, newest last.

## Status

| Build step | State |
| --- | --- |
| 1. ValidatorSet | Done |
| 2. M2 identity registry, compliance, bond | Done |
| 3. M3 tokenised deposit | Not started |
| 4. M4 DvP | Not started |
| 5. M0 rest (genesis, network, Safe, timelock, node5, UPGRADING.md) | Not started |
| 6. M1 permissioning | Not started |
| 7. M6 invariants and faults | Not started |
| 8. M5 Rust service | Not started |
| 9. M7 threat model and write-up | Not started |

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
