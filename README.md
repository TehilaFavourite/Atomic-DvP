# Atomic-DvP

Atomic delivery-versus-payment settlement on a permissioned Ethereum network. A tokenised bond and tokenised bank cash change hands in one transaction: both legs move, or neither does.

The project is a complete, small-scale version of the stack a bank or market infrastructure would need: a four-validator Hyperledger Besu network, an ERC-3643-style security token, a permissioned deposit token, a settlement contract with an explicit instruction lifecycle, multi-signature governance behind a timelock, and an off-chain settlement service in Rust. It runs locally with Docker Compose. It is a learning and demonstration project and has not been audited.

## Contents

- [The problem](#the-problem)
- [Design](#design)
- [Rejected alternatives](#rejected-alternatives)
- [Testing](#testing)
- [Known limitations](#known-limitations)
- [Running it](#running-it)
- [Repository layout](#repository-layout)
- [Cloning](#cloning)

## The problem

When a bond is sold, two things must happen: the seller delivers the bond and the buyer pays. If they happen separately, whoever goes first carries **principal risk**: they may have delivered and never be paid. Traditional markets handle this with intermediaries (central securities depositories, custodians, payment systems), which costs days and reconciliation work between separate ledgers.

If the bond and the cash are both tokens on the same ledger, one transaction can move both. That removes principal risk by construction. It does not remove everything else that a real system needs:

- **Who may hold the bond.** Securities can only be held by investors who passed identity checks, and offering rules apply to every transfer.
- **Who may hold the cash.** A deposit token is a bank's liability to its own customers.
- **What happens when settlement cannot complete.** The buyer may be short of cash, an investor's verification may have lapsed, or a party may change its mind.
- **Retries.** An off-chain service that crashes and restarts must never settle a trade twice.
- **Who runs the network**, who can change that, and what a single compromised operator can do.

This project builds each of those pieces and tests the failure cases, not only the successful path.

## Design

```mermaid
flowchart TB
    subgraph offchain[Off-chain]
        svc[Settlement service<br/>Rust, operator key only]
        parties[Seller and buyer<br/>own keys]
        gov[Governance<br/>Safe 2-of-3 + timelock]
    end
    subgraph chain[Besu network: 4 QBFT validators, node and account allowlists]
        dvp[DvP]
        bond[BondToken]
        cash[TokenisedDeposit]
        reg[IdentityRegistry]
        comp[Compliance]
        vs[ValidatorSet]
    end
    svc -- propose, settle --> dvp
    parties -- affirm, cancel, approve --> dvp
    dvp -- transferFrom seller to buyer --> bond
    dvp -- transferFrom buyer to seller --> cash
    bond -- isVerified --> reg
    bond -- canTransfer --> comp
    gov -- owns every contract --> chain
    vs -. read by consensus .-> chain
```

### Network

Four Besu validators run QBFT consensus. QBFT tolerates `f` faulty validators out of `n = 3f + 1`, so four validators tolerate one, and a block needs three signatures. Finality is immediate: the chain stops rather than forks when it cannot reach quorum, which is the right failure for settlement.

The validator set is not in the genesis block's header. It lives in a contract, [src/ValidatorSet.sol](src/ValidatorSet.sol), which Besu reads on every block. The contract is placed directly into the genesis state by a generator ([scripts/gen-genesis.sh](scripts/gen-genesis.sh)) that computes storage slots from the compiler's storage layout and refuses to run if the contract has anything a genesis allocation cannot represent, such as immutables.

Nodes peer only with allowlisted nodes, and nodes accept transactions only from allowlisted accounts. Gas is free; access is controlled by permissioning, not fees.

### Governance

Every contract is owned by an OpenZeppelin `TimelockController`. The only proposer is a Safe that needs two of three owners. A change to the validator set, or the appointment of any operational key, is therefore: two signatures, a public waiting period, then execution by anyone. Ownership moves in two steps and cannot be renounced.

The network starts with a temporary owner key in genesis; [scripts/deploy-governance.sh](scripts/deploy-governance.sh) deploys the Safe and timelock, hands ownership over, and proves the temporary key no longer works.

### The bond

[src/bond/BondToken.sol](src/bond/BondToken.sol) follows the model of ERC-3643, written from scratch:

- [IdentityRegistry](src/bond/IdentityRegistry.sol) records which wallets are verified investors, with a country and an expiry date. Verification lapses on its own.
- [Compliance](src/bond/Compliance.sol) holds the offering rules: blocked countries and a maximum holding.
- Every transfer checks, in order: the token is not paused, neither wallet is frozen, the **receiver** is verified, and compliance allows it.
- Agents can mint, burn, freeze, pause and force a transfer (for a court order or a lost key). A forced transfer still requires a verified receiver.

### The cash

[src/cash/TokenisedDeposit.sol](src/cash/TokenisedDeposit.sol) is a deposit token in pence. Both sender and receiver must be on the bank's allowlist. Issuers approve accounts, mint and burn. Issuers are replaceable by governance, so a lost issuer key is an inconvenience, not the end of the token.

### Settlement

[src/dvp/DvP.sol](src/dvp/DvP.sol) holds settlement instructions. An instruction names a seller, a buyer, a bond amount, a cash amount and an expiry.

```mermaid
stateDiagram-v2
    [*] --> Proposed: propose (operator or a party)
    Proposed --> Affirmed: both parties affirm
    Affirmed --> Settled: settle (anyone)
    Proposed --> Cancelled: cancel (either party)
    Affirmed --> Cancelled: cancel (either party)
    Proposed --> Expired: time passes
    Affirmed --> Expired: time passes
```

`settle` pulls bonds from seller to buyer and cash from buyer to seller using allowances the parties granted beforehand. The contract never holds either asset. If either leg fails for any reason, the transaction reverts and the other leg is undone; the error says which leg failed and carries the token's own reason. The instruction stays `Affirmed` and can be retried until it expires.

Every instruction has a caller-chosen id that can never be reused. That is what makes retries safe. Every instruction also names the two orders it fills, and an order id can be used once, ever: an order that has backed one instruction cannot back another, even one with a different id.

### The settlement service

[service/](service/) is a Rust program built on `alloy`. It matches buy and sell orders, proposes each match as an instruction, waits for both parties to affirm on-chain, and submits settlement.

It keeps no database. An order's id is a hash of its contents and a random nonce, and a trade's id is a hash of its two order ids. Before matching, the service asks the contract which orders have already been used and leaves them out; on every pass it reads each instruction's state and takes the one step that state calls for. A restart, a crash between steps or a lost response all resume from what the chain says, and reordering or editing the orders file between runs cannot fill an order twice.

The service holds one key, which can only propose. It cannot affirm for a party or move anyone's assets.

## Rejected alternatives

Each of these is recorded with its context in [docs/decisions.md](docs/decisions.md).

| Decision | Chosen | Rejected, and why |
| --- | --- | --- |
| Moving the two legs | Allowance pull in one transaction | **Escrow**: the contract would hold bonds and cash, so it would need to be a verified investor and a bank customer, and cancel and expiry would need refund paths where assets could get stuck. **Hash time-locked contracts**: they solve atomicity across two ledgers; on one ledger a transaction is already atomic. |
| A failed settlement | Revert, instruction stays `Affirmed` | **A stored `Failed` state**: recording it means the transaction must succeed, so the first leg would have to be reversed by hand. |
| Cancelling | Either party, alone | **Both must agree**: with no escrow a party can always block settlement by removing its allowance, so the rule would add nothing. |
| Validator changes | A contract owned by Safe and timelock | **Besu's block-header voting**: validators vote among themselves, with no multi-signature approval and no delay. |
| Validator contract | Hand-written, no dependencies | **OpenZeppelin building blocks**: genesis bytecode would depend on the library version. **Besu's example contract**: archived and written for an old compiler. |
| Roles | One owner plus replaceable agents | **OpenZeppelin `AccessControl`**: more flexible, harder to read; the two-level model is what ERC-3643 itself uses. **A single owner key**: one lost key would be fatal. |
| Investor identity | A registry written by a KYC agent | **Full ONCHAINID with signed claims**: the rule the token enforces is the same; the claim machinery was out of scope. The cost is that trust rests on the agent key. |
| Compliance | One contract, fixed stateless rules | **Modular compliance with transfer hooks**: needed only for stateful rules such as holder counts. |
| Network access | Besu's file-based allowlists | **Onchain permissioning**: no longer present in the Besu version used. |
| Gas | Free | **Pre-funding every account**: fees do no useful work on a permissioned network. |
| An order matched twice | Order ids are single-use in the contract | **A fill record in the service**: a second source of truth, and no protection against another proposer. **Tracking filled quantity on-chain**: keeps partial fills, but the contract would have to verify signed orders to know their size. |
| Service state | None; the chain is the record | **A local database**: a second source of truth that can disagree with the chain after a crash. |
| Safe contracts | Published artifacts, verified by code hash | **Compiling Safe locally**: a different compiler setting would produce bytecode that matches nothing published. |

## Testing

| Layer | What | Where |
| --- | --- | --- |
| Unit and fuzz | 207 Foundry tests in 14 suites, covering every contract | [test/](test/) |
| Named failure cases | 39 tests, one or more per way settlement can fail: expiry, insufficient cash, compliance failing at settlement time, double settlement, cancelling after affirming, a token returning `false`, an order used twice | [test/dvp/DvP.failures.t.sol](test/dvp/DvP.failures.t.sol) |
| Invariants | 25 invariants in 5 suites, checked after every call in long random sequences | [test/invariant/](test/invariant/) |
| Governance | The timelock and Safe flow against the validator set, including rejected paths | [test/governance/](test/governance/), [scripts/deploy-governance.sh](scripts/deploy-governance.sh) |
| Service | 35 Rust tests: order ids, matching, the state-to-action rule, an in-memory ledger that drops responses after the write took effect, and seeded campaigns that reorder and edit the orders file between runs | [service/src/](service/src/) |
| Live network | Scripts that run against the real four-node network and assert results | [scripts/](scripts/) |

The invariants that matter most:

- The supply of each token equals what was minted minus what was burned, and equals the sum of balances.
- No instruction ever settles one leg without the other.
- An expired instruction never settles. Nothing settles twice.
- No order ever backs two instructions.
- The DvP contract never holds assets.
- Only verified wallets are ever credited with bonds; unapproved accounts can never pay cash.
- The validator set always has between 4 and 32 distinct, non-zero members, and only its owner changes it.

To show the invariants can fail, each suite was run once against a deliberately broken contract (for example, with the expiry check removed or the cash-leg failure swallowed). Every break was caught. This was done by hand and is not automated.

Live scripts and what they showed:

- [scripts/fault-validators.sh](scripts/fault-validators.sh): with one validator stopped the chain continues; with two it halts on a single agreed head, and a submitted transaction waits; when a validator returns the chain resumes and the transaction is mined.
- [scripts/integration-validator5.sh](scripts/integration-validator5.sh): a fifth validator is added through governance after it has synced, proposes a block, and is removed.
- [scripts/test-permissioning.sh](scripts/test-permissioning.sh): an unlisted account is refused by every node; an unlisted node gets no peers.
- [scripts/demo-settlement.sh](scripts/demo-settlement.sh): the service runs five times. One trade settles exactly once, a cancelled trade is left alone, and a rerun sends no transaction at all. Then the orders file is reordered and edited so that, from the file alone, a settled order would be matched again: the service proposes nothing, and proposing it by hand is refused by the contract.

Two findings came out of testing rather than design:

- **EIP-7702 side-steps the account allowlist.** An account that is not allowed to send transactions can still act on-chain, as `msg.sender`, if an allowed account sponsors a delegation for it. The allowlist controls who may send, not who may act. Asset safety does not depend on it, because the tokens and the DvP contract do their own checks.
- **Recovery from a halt is not instant.** QBFT doubles its round timeout after each failed round. After a 40 second halt the chain came back in about a minute; after a 10 minute halt it took about 9 minutes.

## Known limitations

The full analysis is in [docs/threat-model.md](docs/threat-model.md). The main points:

- **Not audited, not production-ready.** Keys are files next to their passwords on one machine. The timelock delay is 60 seconds.
- **No delivery guarantee.** Without escrow, a party can affirm and then empty its account or cancel. The other side loses the trade, never the asset.
- **Operational keys are powerful.** A cash issuer can mint without a cap. A bond agent can force-transfer any holding to a verified wallet. Governance can dismiss them, but only after the timelock delay, and there is no fast pause.
- **Simplified identity.** A wallet is verified because an agent said so; there are no signed claims and no link between two wallets of one investor, so the holding limit is per wallet.
- **No privacy.** Every validator and participant can read every balance and trade.
- **Four validators tolerate one fault.** Two offline halt the chain; two malicious break its safety guarantee.
- **Account permissioning has gaps**: it is not re-checked on blocks from other validators, the allowlist is a static file, and EIP-7702 side-steps it.
- **The service is minimal.** Orders come from an unsigned JSON file, so the contract cannot tell who placed an order: a compromised operator could burn open orders through proposals that expire, though it could not take assets, because both parties must affirm (the fix is EIP-712 signed orders); an order fills whole or not at all, with no partial fills; an order whose trade was cancelled or expired is spent and must be placed again; and there is one bond and one cash token per DvP contract with no batch settlement.
- **No monitoring or alerting**, and the mutation checks are manual.

## Running it

Requirements: Docker with Compose, [Foundry](https://getfoundry.sh) 1.9, Rust 1.94 or newer, `jq` and `curl`. The Besu image is pinned by digest in [compose.yaml](compose.yaml).

Contract tests need nothing else:

```sh
forge test                          # fast invariant profile
FOUNDRY_PROFILE=deep forge test     # longer invariant campaigns
(cd service && cargo test && cargo clippy --all-targets -- -D warnings)
```

To start the network from nothing:

```sh
scripts/gen-node-keys.sh 5          # four validators and the spare fifth node
scripts/gen-governance-keys.sh      # encrypted keystores for every role
scripts/gen-static-nodes.sh
scripts/gen-permissions.sh
scripts/gen-genesis.sh
docker compose up -d
scripts/check-network.sh
```

Then, in order:

```sh
scripts/deploy-governance.sh        # Safe, timelock, ownership handover
scripts/deploy-system.sh            # bond, cash, DvP, demo seller and buyer (--redeploy after a contract change)
scripts/demo-settlement.sh          # the settlement service, end to end
```

The other live checks can run at any point after governance is deployed: `scripts/integration-validator5.sh`, `scripts/test-permissioning.sh` and `scripts/fault-validators.sh`. The last one stops validators on purpose and takes a few minutes to recover.

Everything the scripts generate (keys, genesis, allowlists, deployment addresses) is git-ignored. Upgrading Besu one validator at a time is described in [UPGRADING.md](UPGRADING.md).

## Repository layout

| Path | Contents |
| --- | --- |
| [src/](src/) | Contracts: `ValidatorSet`, `access/`, `bond/`, `cash/`, `dvp/` |
| [test/](test/) | Foundry unit, fuzz and invariant tests |
| [script/](script/) | Foundry deployment scripts |
| [scripts/](scripts/) | Shell scripts: key and genesis generation, deployment, live tests |
| [service/](service/) | The Rust settlement service |
| [network/](network/) | Network configuration; generated files are git-ignored |
| [docs/decisions.md](docs/decisions.md) | Every design decision: context, options, choice, consequences |
| [docs/threat-model.md](docs/threat-model.md) | STRIDE threat model |
| [docs/review-notes.md](docs/review-notes.md) | Study notes per milestone |

## Cloning

Solidity dependencies are git submodules pinned to release tags, so clone recursively:

```sh
git clone --recursive https://github.com/TehilaFavourite/Atomic-DvP.git
```

If you already cloned without `--recursive`, fetch the pinned dependencies with:

```sh
git submodule update --init --recursive
```
