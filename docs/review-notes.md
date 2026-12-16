# Review notes

Written during build mode so I can learn and defend the code afterwards. One section per build step, newest last.

## Status

| Build step | State |
| --- | --- |
| 1. ValidatorSet | Done |
| 2. M2 identity registry, compliance, bond | Not started |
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
