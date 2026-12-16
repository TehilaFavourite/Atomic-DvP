# Threat model notes (input for M7)

Notes collected while building, to feed the M7 STRIDE threat model.

## Validator keys (from M0)

- In this project each validator's node key is a plain file on the host disk (`network/nodes/nodeN/key`, mode 600, git-ignored). Inside the container it is copied into a memory-only tmpfs readable only by the `besu` user.
- Anyone who can read the host file, or who gains root on the host or in the container, can copy the key and sign consensus messages as that validator. A file key cannot be revoked or rotated without changing the validator set.
- A production network would keep validator keys in an HSM or a remote signer, so the key never exists as a file and signing can be restricted, logged and rate-limited.

## Bond token and identity (from M2)

- Every bond agent can mint, burn, freeze, pause and force-transfer. A stolen token-agent key can move any holder's bonds to any verified wallet. Mitigation: governance dismisses the agent (`removeAgent`); detection relies on the `ForcedTransfer`, `Transfer` and `AddressFrozen` events.
- A stolen KYC-agent key can register any wallet as verified, which defeats the receiver check. The registry cannot tell a real attestation from a forged one.
- `transfer` checks only the receiver's identity (as ERC-3643 specifies), so a holder whose verification lapsed or was deleted can still sell to a verified investor. Freezing the wallet is the control that stops that.
- EIP-7702: a verified EOA can delegate to code. It cannot send bonds to unverified wallets, but it can act as a wrapper that gives third parties economic exposure.
- The holding limit is per wallet, not per investor.

## Tokenised deposit (from M3)

- A stolen issuer key can approve any account and mint without limit until governance dismisses it. There is no mint cap, rate limit or second approval. Newly minted cash could be used to buy bonds through DvP before the key is dismissed; those settlements are final on-chain.
- An issuer can burn from any account. That is the bank correcting its own ledger, but it means holders trust the issuer not to do it wrongly.
- Removing an account from the allowlist freezes its balance in place.

## DvP (from M4)

- No escrow: a party can affirm and then spend its balance, remove its allowance or cancel. The counterparty loses nothing but the trade; there is no penalty for failing to deliver.
- Parties give the DvP contract a standing allowance. It is only ever used for instructions that party has affirmed, and the tokens are fixed at deployment, but a bug in DvP would expose every approved balance. Approving exact amounts per trade limits that.
- Anyone can call `settle` on an affirmed instruction. The caller chooses only the timing, within the window both parties agreed to.
- A compromised operator can only create proposals (spam). It cannot affirm, settle anything unaffirmed, cancel or move assets.
- Bond agents, KYC agents, cash issuers and compliance governance can each block a settlement (freeze, pause, remove identity, remove from allowlist, change rules). That is intended, but it means those keys can deny service.
- `block.timestamp` decides expiry. A QBFT proposer can shift the timestamp by a few seconds, enough to settle or block an instruction right at its expiry.

## Governance and network setup (from M0)

- Until `scripts/deploy-governance.sh` finishes, the temporary genesis owner key alone controls the validator set, with no approval and no delay. After the handover its calls revert (tested on the live network).
- The Safe needs 2 of 3 owner keys. One stolen key can do nothing; two can schedule any validator change, and the 60 s local delay gives almost no time to cancel. Production would use 24 to 48 hours and monitoring of `CallScheduled` events.
- The executor role is open. Anyone who can transact can execute a ready operation, but cannot change its target or calldata.
- The timelock deployer is admin for one transaction before renouncing.
- Governance keystores sit beside their password file on the local machine.
- Free gas: there is no fee to price out spam. Account permissioning (M1) and the per-transaction gas cap are the controls.
- Safe artifacts are fetched from npm. A compromised registry is caught by the pinned sha512 and by the code-hash check against `safe-deployments`, but both pins were taken from npm on the same day; an independent check would compare the code hash with the canonical Safe deployment on a public chain.

## Permissioning (from M1)

- Account permissioning is enforced per node, at the transaction pool and when building a block. Blocks from other validators are not re-checked. One compromised or misconfigured validator can include transactions from any sender in the blocks it proposes.
- EIP-7702 side-step (tested): an unlisted account can act on-chain, as `msg.sender`, through a type-4 transaction sponsored by an allowlisted account. The sender allowlist is not a list of who can act.
- The allowlist file is static. Removing a compromised account means regenerating the file and restarting every node; until the last node restarts, that node still accepts the account's transactions.
- Node permissioning identifies peers by enode (public key, IP, port). A stolen node key plus the right IP is accepted.
- RPC is bound to localhost with no authentication. Anyone with local access can submit signed transactions and read all state; all chain data is visible to every node operator (no privacy between participants).

## Availability (from M6)

- Two of four validators offline halts the chain. Nothing forks and pending transactions survive, but no settlement can happen, and instructions can pass their expiry during the halt.
- Recovery after a halt takes roughly as long as the halt lasted, because round timeouts double. An attacker who can keep two validators down for an hour delays settlement for well over an hour.
- One slow or offline validator halves throughput on its proposer turns even though the chain continues.

## Settlement service (from M5)

- The service holds one key: the DvP operator. With it an attacker can propose any number of instructions (spam, and noise for the parties), but cannot affirm, and so cannot settle anything the parties did not affirm on-chain. The key is an encrypted keystore with the password in a file next to it; anyone who can read both has the key.
- Orders come from a JSON file with no signatures. A forged order becomes at most a proposed instruction that the named party never affirms. The on-chain affirmation is the real consent; the orders file is not.
- Trade ids are derived from two order ids, and an order id includes a 32-byte random nonce, so neither can be guessed without seeing the order. Someone who has seen the order book and may propose (an operator or a party) can still propose an instruction under an expected trade id with different terms; the service detects the mismatch and refuses to act (`TermsMismatch`).
- Fixed after M5: the orders file no longer has to be append-only. An order id is a hash of the order's contents and nonce, and `DvP.propose` refuses a second instruction for an order id (`OrderAlreadyUsed`), so reordering or editing the file cannot fill an order twice. Tested in Solidity, in Rust and live.
- Order ids are opaque to the contract and orders are unsigned. Only an operator, or an account naming itself as a party, may propose, and an unspent order id is known only to its owner and the operator. So the realistic attack is a compromised operator burning orders through proposals that are never affirmed and expire. It is loss of service, not theft: nothing settles without both parties' own affirmations. The fix is EIP-712 signed orders.
- An edited order is a new order. It can become a new instruction, which still needs both parties to affirm.
- The service trusts its RPC node. A lying node could say `Affirmed` when it is not (the settle then reverts on honest validators) or hide a settlement (the service resends and the contract rejects it). It cannot cause a double settlement; it can cause delay and wasted transactions.
- Settlement is permissionless, so the service is not a single point of failure for settling: either party can call `settle` on an affirmed instruction. It is a single point of failure for proposing matched trades.
- No retry of a write without re-reading state. If the service is killed after sending `settle` and before seeing the receipt, the next run reads `Settled` and sends nothing (tested live and in unit tests).
