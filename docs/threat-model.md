# Threat model

A STRIDE-style threat model for the atomic DvP system: a four-validator QBFT Besu network, an ERC-3643-style bond, a tokenised deposit, a DvP contract and a Rust settlement service.

It covers the four scenarios the project set out to analyse: a compromised validator, a compromised issuer key, a compromised settlement service and a malicious participant. Each scenario states what the attacker holds, what they can do under each STRIDE heading, what limits the damage, and what remains.

A control marked **tested** has a test or script in this repository that exercises it. A control marked **by design** follows from the code or from QBFT but has no dedicated test here. This is a local demonstration network, and several limits below would not be acceptable in production; they are listed plainly in the last section.

## What is being protected

| Asset | Why it matters |
| --- | --- |
| Bond balances (`BondToken`) | Ownership of the security. Only verified investors may hold it. |
| Cash balances (`TokenisedDeposit`) | A bank's liability to its customers. Supply must match what the bank issued. |
| Settlement atomicity (`DvP.settle`) | Both legs move or neither does. A one-legged settlement is a direct loss. |
| Instruction integrity | Parties, amounts and expiry cannot change after proposal; nothing settles without both parties' own affirmation. |
| The validator set (`ValidatorSet`) | Whoever controls it controls block production. |
| Liveness | Trades have an expiry. A chain that stops makes them fail. |

## Who is trusted with what

| Actor | Key | Powers |
| --- | --- | --- |
| Governance | Safe (2 of 3 owners) behind a `TimelockController` | Owns every contract. Changes the validator set; appoints and dismisses agents; swaps the registry and compliance contracts. Every action waits out the timelock delay. |
| Validators (4) | Node keys | Order transactions and produce blocks. Three must agree to finalise a block. |
| KYC agent | Agent on `IdentityRegistry` | Registers, expires and deletes investor identities. |
| Token agent | Agent on `BondToken` | Mint, burn, freeze, pause, forced transfer. |
| Cash issuer | Agent on `TokenisedDeposit` | Approves accounts, mints and burns cash. |
| Operator (settlement service) | Agent on `DvP` | Proposes instructions. Nothing else. |
| Participants | Their own keys | Affirm, cancel, transfer their own assets, approve the DvP contract. |

Trust boundaries: between a participant and the service (an unsigned orders file); between the service and its RPC node; between a node and the other validators (consensus and gossip); between operational keys and governance (the timelock).

## Scenario 1: a compromised validator

The attacker has one validator's node key and controls that node. The key is a file on the host disk in this project.

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Spoofing | Sign consensus messages and blocks as that validator, from any machine. | One signature is one vote of four. A block needs three. **By design** (QBFT quorum). | The key cannot be revoked; the validator must be voted out. |
| Tampering | Propose a block with an invalid state transition, or two different blocks for the same height. | Honest validators re-execute every block and refuse to commit an invalid one. With one faulty validator, two conflicting blocks cannot both reach three commits. **By design.** | With **two** compromised validators the safety guarantee is gone: four validators tolerate one fault, not two. |
| Tampering | On its proposer turn, choose which transactions go in and in what order, and shift the block timestamp by a few seconds. | The other three proposers include what it leaves out, within a few blocks. Instruction terms are fixed, so ordering cannot change a price. | It can settle or block an instruction that is right at its expiry. It can order its own transactions ahead of others in its blocks. |
| Tampering | Include transactions from accounts that are not on the account allowlist. | None at network level: Besu checks the allowlist at the pool and when building a block, and does not re-check imported blocks (Besu documentation, recorded in `docs/decisions.md`). | The account allowlist holds only while every validator enforces it. Asset safety does not depend on it: the tokens and DvP do their own checks. |
| Repudiation | Deny having withheld or reordered. | Blocks are signed by their proposer; missed turns show as round changes in every node's log. | No automated monitoring or alerting exists in this project. |
| Information disclosure | Read all chain state and the transaction pool: every balance, every instruction, every pending trade. | None. There is no privacy layer. | Any validator operator sees everything. Acceptable only if all operators may see all trades. |
| Denial of service | Go silent. Its proposer turns time out. | Three of four is still a quorum; the chain continues. **Tested**: `scripts/fault-validators.sh` (9 blocks in 30 s instead of 15). | Throughput drops, and the fault budget is spent: one more failure, malicious or accidental, halts the chain. |
| Denial of service | With a second validator down: halt the chain. | The chain halts, it does not fork; pending transactions survive and are mined after recovery. **Tested**: `scripts/fault-validators.sh`. | Instructions can expire during the halt. Recovery took 67 s after a 40 s halt and about 9 minutes after a 10 minute halt, because round timeouts double. |
| Elevation of privilege | Try to change the validator set or act as a contract owner. | A validator key has no role in any contract. `ValidatorSet` is owned by the timelock. **Tested**: `test/governance/TimelockValidatorSet.t.sol`, `scripts/deploy-governance.sh`. | None from the key itself. |

Response: governance removes the validator through the Safe and timelock. `ValidatorSet` refuses to go below four validators, so a replacement must be added first (**tested** as a full add-then-remove run in `scripts/integration-validator5.sh`). In production the key would live in an HSM or remote signer and the delay would be hours, with monitoring of round changes.

## Scenario 2: a compromised issuer key

"Issuer" here means an operational key that can create assets or entitlement. There are three; they are separate keys on separate contracts, so each is analysed on its own.

### 2a. Cash issuer (`TokenisedDeposit` agent)

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Spoofing | Act as the bank: every call looks like a legitimate issuer action. | Every action emits an event with the caller's address. | Nothing on-chain distinguishes a stolen key from its owner. |
| Tampering | Mint any amount to any account it first approves. Burn from any account. | No cap, no rate limit, no second approval. | **The largest single-key risk in the system.** Minted cash can buy bonds through DvP; those settlements are final. |
| Repudiation | The real issuer can claim a mint was the thief, or the reverse. | Events give time, amount and key, not the human. | Needs off-chain logging of who used the key. |
| Information disclosure | Nothing beyond what is public on-chain. | | |
| Denial of service | Remove accounts from the allowlist (freezing their cash and failing their settlements) or burn their balances. | A new issuer can re-approve and re-mint after the key is dismissed. | Trades that expired in the meantime are lost. |
| Elevation of privilege | Try to appoint more issuers or take ownership. | `addAgent`, `removeAgent` and ownership are owner-only; the owner is the timelock. **Tested**: `test/access/Access.t.sol`, `test/cash/TokenisedDeposit.t.sol`. | None. |

Response: governance calls `removeAgent(stolen)` and `addAgent(new)`; no migration is needed (**tested**: `test_issuerKeyLost_governanceAppointsReplacement` and `test_issuerKeyStolen_dismissedIssuerIsPowerlessAndMintIsReversible` in `test/cash/TokenisedDeposit.t.sol`). The new issuer can unapprove the thief's accounts and burn what is still there. What was already paid to honest counterparties cannot be recalled by the contract. The delay before dismissal is at least the timelock delay, which is the cost of having no fast "pause" on this token.

### 2b. Bond token agent (`BondToken` agent)

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Tampering | Mint bonds; burn anyone's bonds; `forcedTransfer` anyone's bonds. | Mint and forced transfer still require a **verified** receiver. **Tested**: `test/bond/BondToken.t.sol`, and `invariant_onlyVerifiedWalletsAreCredited` in `test/invariant/BondToken.invariant.t.sol`. | The thief needs a verified wallet to receive into: its own, if it is an investor, or one obtained with a KYC key. Burning needs nothing. |
| Denial of service | Pause the token or freeze wallets: every bond leg fails. | Settlement reverts whole; no cash moves without bonds. **Tested**: `test_complianceAtSettlement_*` in `test/dvp/DvP.failures.t.sol`. | Trading stops until governance dismisses the key. |
| Elevation of privilege | Replace the registry or compliance contract to weaken checks. | `setIdentityRegistry` and `setCompliance` are owner-only. **Tested.** | None. |

### 2c. KYC agent (`IdentityRegistry` agent)

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Spoofing | Register any wallet as a verified investor. | The registry stores the agent's word; there is no signed claim to check (a deliberate simplification of ERC-3643's ONCHAINID). | The receiver check is only as good as this key. |
| Tampering | Change countries or expiry dates to slip past or trigger compliance rules. | Compliance rules are owner-only. | A forged identity still has to obtain bonds from a seller or a token agent. |
| Denial of service | Delete or expire identities: those investors can no longer receive bonds. | They keep what they hold; governance replaces the agent and identities are re-registered. | Settlements to them fail until then. |

Spoofing, repudiation, information disclosure and elevation of privilege for 2b and 2c are the same as in 2a: actions are attributed to a key, not a person; nothing private is exposed; and no agent can appoint agents or reach ownership.

The combination to worry about is a token agent key plus a KYC agent key: verify a wallet, then force-transfer everyone's bonds to it. The keys are separate for that reason.

## Scenario 3: a compromised settlement service

The attacker controls the service host: the operator key, the orders file, the binary and its RPC connection.

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Spoofing | Propose instructions naming any seller and buyer, at any price. | Proposing does not affirm. Each party must send its own `affirm`. **Tested**: `test/dvp/DvP.t.sol`, and live in `scripts/demo-settlement.sh` (operator `affirm` reverts with `NotParty`). | A party that affirms without reading the on-chain terms could accept a bad price. Affirming is the party's signature; wallets must show the terms. |
| Tampering | Edit the orders file or the matching to change who trades with whom. | Same control: the on-chain terms are what parties affirm. | The service is trusted for *fair matching*, not for custody. A crooked match that both parties affirm will settle. |
| Tampering | Reorder or edit the orders file, or re-run matching, so an order that already traded is matched again. | An order id is a hash of the order's contents and nonce, and `DvP.propose` accepts an order id once, ever (`OrderAlreadyUsed`). **Tested**: `test_orderReuse_*` in `test/dvp/DvP.failures.t.sol`, `invariant_noOrderBacksTwoInstructions`, the Rust test `no_order_fills_twice_however_the_file_is_reordered_and_edited`, and run 4 of `scripts/demo-settlement.sh`. | An edited order is a new order with a new id. It can become a new instruction, which settles only if both parties affirm it. |
| Tampering | Settle early, late, twice, or one leg only. | `settle` requires `Affirmed` and not expired, flips to `Settled` before the token calls, and reverts whole if either leg fails. **Tested**: `test_doubleSettlement_*`, `test_expiry_*`, `test_insufficientCash_*` in `test/dvp/DvP.failures.t.sol`; the system invariants; live in `scripts/demo-settlement.sh`. | The attacker chooses the moment of settlement inside the window both parties agreed. Anyone could already. |
| Repudiation | Deny having proposed something. | `InstructionProposed` records the proposer. | As with every key: the event names a key, not a person. |
| Information disclosure | Read the whole order book before it is matched. | None. | Front-running knowledge of orders. Orders are not confidential from the operator in this design. |
| Denial of service | Stop proposing, or propose junk. | Parties can propose and settle for themselves. Governance dismisses the operator. | No matching happens while the service is down or hostile. Free gas means junk proposals cost nothing. |
| Denial of service | **Burn orders.** Orders are unsigned, so `propose` cannot check that an order id belongs to the trade it is used in. The operator knows every order id and can name each one in a junk instruction that nobody affirms. The order is spent the moment the proposal lands, and the instruction then sits until it expires. | This is loss of service only, not theft: nothing moves without `settle`, and `settle` needs both parties' own `affirm`, which the operator cannot send. Each burn is an `OrdersConsumed` event naming the proposer. Governance dismisses the operator. | Every open order can be burned in one burst at no cost, and each party must place a new order (new nonce). Not fixed here. The fix is EIP-712 signed orders: `propose` verifies each party's signature over the order's terms, so an order can only be spent in an instruction that matches what its owner signed. See "Unsigned orders" below. |
| Elevation of privilege | Use the operator role to move assets, cancel, or affirm. | The role grants `propose` only. Allowances to DvP are usable only by `settle` on an affirmed instruction. **Tested**: `test/dvp/DvP.t.sol`, `invariant_dvpNeverHoldsAssets` in `test/invariant/System.invariant.t.sol`. | None. |

A lying RPC node, a crash or a restart cannot cause a double settlement: the service decides every step from contract state and never resends a write without reading the state again (**tested**: `a_lost_settle_response_does_not_cause_a_second_settlement`, `settles_once_affirmed_and_a_rerun_sends_nothing`, and the live runs in `scripts/demo-settlement.sh`).

The design choice that makes this scenario mild is that the service holds no assets and no party's consent. Its key is worth spam.

## Scenario 4: a malicious participant

The attacker is an onboarded seller or buyer: a verified investor and an approved bank customer, with their own key.

| STRIDE | What the attacker can do | What limits it | What remains |
| --- | --- | --- | --- |
| Spoofing | Propose instructions that name someone else as counterparty. | The named party must affirm for itself. `affirm` from anyone else reverts. **Tested.** | Proposal spam aimed at a victim. |
| Tampering | Affirm, then empty the account, remove the allowance, or cancel. | Settlement reverts whole; the honest side keeps its asset. **Tested**: `test_insufficientCash_*`, `test_cancelAfterAffirming_*`. | **Settlement risk without principal risk.** The honest party loses the trade and the time, and there is no penalty. This is the price of having no escrow. |
| Tampering | Use a token that re-enters `settle`, or returns `false` instead of reverting. | Tokens are fixed at deployment (`immutable`); the state changes before the calls; a `false` return is treated as failure. **Tested**: `test_doubleSettlement_reentrantSettleFromTokenReverts` and `test_tokenReturnsFalse_*` in `test/dvp/DvP.failures.t.sol`. | None for the two deployed tokens. |
| Tampering | Sell bonds to an unverified buyer, or to a blocked country, or past the holding limit. | The bond checks the receiver at the moment of transfer, including inside settlement. **Tested**: `test_complianceAtSettlement_*`, bond invariants. | A holder whose own verification has lapsed can still *sell* (ERC-3643 checks the receiver only). Freezing is the control. The holding limit is per wallet, so two wallets hold twice the limit. |
| Tampering | Settle after expiry, or revive a cancelled instruction. | Expiry is checked against block time in `affirm` and `settle`; ids are never reusable. **Tested**: `test_expiry_*`, `invariant_expiredInstructionNeverSettles`. | None. |
| Repudiation | Deny having agreed to a trade. | `InstructionAffirmed` carries the party's address and comes from a transaction they signed. | With EIP-7702 delegation, "the party's address acted" can mean code the party delegated to. |
| Information disclosure | Read every other participant's balances and trades from chain state. | None. | No confidentiality between participants. |
| Denial of service | Spam proposals. With sight of the order book (which a participant does not normally have; see "Unsigned orders" below): spend someone's order id in a junk instruction, or take an expected trade id with other terms. | Order and trade ids include a random 32-byte nonce, so they cannot be guessed. The service refuses an instruction under its id with different terms (**tested**: `refuses_an_instruction_with_our_id_but_different_terms`) and drops a trade whose order was taken (**tested**: `an_order_used_after_planning_drops_the_trade_without_sending`). Account permissioning identifies the sender. | Orders are unsigned, so the contract cannot tell who placed one. A cancelled order is spent: a counterparty who affirms and cancels costs the other side its order. No fee makes spam free. |
| Elevation of privilege | Call agent or owner functions. | Every one checks `msg.sender`. **Tested** in each contract's unit tests (non-owner and non-agent callers revert) and, for the validator set, by `invariant_onlyOwnerChangesState`. | None. |
| Elevation of privilege | Let a non-onboarded third party act through them (EIP-7702 sponsorship). | **Tested finding** (`scripts/test-permissioning.sh`): an account that is not on the sender allowlist became `msg.sender` through a type-4 transaction sponsored by an allowlisted account. The third party still cannot hold bonds or cash; it can call functions that are safe for anyone (`settle`, `expire`, `timelock.execute`). | The sender allowlist is a list of who may send, not of who may act. The sponsor is identifiable. Closing the gap needs a Besu plugin. |

## Cross-cutting: governance

Governance is outside the four scenarios but sits above all of them.

- One Safe owner key does nothing; two can schedule anything, including replacing every agent and the validator set. **Tested**: one signature is rejected, early execution is rejected, altered calldata is rejected (`scripts/deploy-governance.sh`, `test/governance/TimelockValidatorSet.t.sol`).
- The local timelock delay is 60 seconds, which gives no real time to notice and cancel. Production would use 24 to 48 hours and watch `CallScheduled`.
- The same delay slows down the *response* to every scenario above: dismissing a stolen agent key takes at least the delay. A longer delay protects against a governance takeover and exposes the system longer to a stolen agent key. A production design would add a narrowly scoped fast path (for example a guardian that can only pause) rather than shorten the delay.
- Ownership cannot be renounced and moves in two steps, so it cannot be lost to a typo. **Tested.**

## Residual risks, most serious first

1. **Unlimited minting by a single cash issuer key**, with no cap, rate limit or fast pause.
2. **Token agent plus KYC agent** together can take every bond. Each alone is limited; the separation is the control.
3. **Two faulty validators** break the safety assumption, and two offline halt the chain with slow recovery.
4. **Keys are files** next to their passwords on one machine. Acceptable for a disposable local network only.
5. **No privacy**: every validator and participant sees every balance and trade.
6. **No delivery guarantee**: a party can walk away after affirming at no cost.
7. **Sender allowlist gaps**: not re-checked on imported blocks; side-stepped by EIP-7702 sponsorship; static file needing restarts to change.
8. **A 60 second timelock** and no monitoring of governance, agent or consensus events.
9. **Free gas**: spam is limited only by the allowlist and the per-transaction gas cap.
10. **Unsigned orders**: a compromised operator can burn every open order through proposals that are never affirmed. Loss of service, not of assets. Fix: EIP-712 signed orders.
11. **The contracts are unaudited**, and the mutation checks that show the invariants can fail were run by hand, not in CI.

## Unsigned orders

Stated precisely, because it is easy to overstate.

- **Who can propose.** `DvP.propose` accepts a call from a DvP operator, or from an account that names itself as the seller or the buyer of the instruction. Nobody else. In normal running only the operator proposes.
- **Who knows an unspent order id.** An order id contains a 32-byte random nonce and appears on-chain only in `OrdersConsumed`, at which point it is already spent. Before that it is known to the party that placed it and to the operator, which holds the orders file. So the realistic attacker is a **compromised operator** (its key, or the orders file together with any key that may propose). A participant would first need the order book to leak, and would have to name itself as one side of the junk instruction, which identifies it.
- **The attack.** The operator proposes instructions that use real order ids with terms nobody will affirm. `DvP._consumeOrder` records each id as used at once and never clears it. The instructions stay `Proposed` until they expire (the operator cannot cancel; a party can). Every order named is dead and its owner must place a new one.
- **What it cannot do.** It cannot take bonds or cash. Assets move only in `settle`, which requires both parties to have sent `affirm` for the exact on-chain terms from their own keys. A burned order was never affirmed by anyone.
- **Cost and detection.** Free (no gas price), limited by the per-transaction gas cap. Each burn emits `OrdersConsumed` and `InstructionProposed` with the proposer's address. There is no alerting on them.
- **Recovery.** Governance removes the operator through the timelock and appoints a new key; parties place new orders. Parties can also propose for themselves in the meantime.
- **The fix, not built.** EIP-712 signed orders. Each party signs its order (side, account, quantity, price, nonce) under a domain that binds the chain id and the DvP address. `propose` recovers both signers, checks they are the seller and the buyer, and checks the instruction's amounts against the signed terms. An order can then only be spent in an instruction consistent with what its owner signed, so a junk proposal reverts. The same change would let the contract know each order's size, which is what partial fills need.

## What this model does not cover

Host and container hardening, the supply chain of Besu, Foundry and the Rust crates beyond version and digest pinning, legal finality of settlement, key ceremonies, and the off-chain bank ledger behind the deposit token.
