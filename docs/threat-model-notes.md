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
