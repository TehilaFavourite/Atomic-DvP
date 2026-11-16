# Threat model notes (input for M7)

Notes collected while building, to feed the M7 STRIDE threat model.

## Validator keys (from M0)

- In this project each validator's node key is a plain file on the host disk (`network/nodes/nodeN/key`, mode 600, git-ignored). Inside the container it is copied into a memory-only tmpfs readable only by the `besu` user.
- Anyone who can read the host file, or who gains root on the host or in the container, can copy the key and sign consensus messages as that validator. A file key cannot be revoked or rotated without changing the validator set.
- A production network would keep validator keys in an HSM or a remote signer, so the key never exists as a file and signing can be restricted, logged and rate-limited.
