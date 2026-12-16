//! Error type for the settlement service.

use alloy::primitives::B256;
use thiserror::Error;

/// Everything that can go wrong in the service.
#[derive(Debug, Error)]
pub enum ServiceError {
    /// A file could not be read.
    #[error("cannot read {path}: {source}")]
    ReadFile {
        path: String,
        #[source]
        source: std::io::Error,
    },

    /// A file was read but is not valid JSON of the expected shape.
    #[error("cannot parse {path}: {source}")]
    ParseFile {
        path: String,
        #[source]
        source: serde_json::Error,
    },

    /// A required field is missing from the deployments file.
    #[error("deployments file has no `{0}`")]
    MissingDeployment(&'static str),

    /// The order book is not usable (duplicate ids, zero quantities, and so on).
    #[error("invalid order `{id}`: {reason}")]
    InvalidOrder { id: String, reason: String },

    /// The operator keystore could not be decrypted.
    #[error("cannot open keystore: {0}")]
    Keystore(String),

    /// The RPC URL is not a valid URL.
    #[error("invalid RPC URL `{0}`")]
    InvalidRpcUrl(String),

    /// The node could not be reached, or answered with a transport-level error.
    /// These are the errors worth retrying.
    #[error("RPC transport error: {0}")]
    Transport(String),

    /// The node answered, and the answer was a rejection or a revert.
    #[error("call rejected: {0}")]
    Rejected(String),

    /// A transaction was mined but reverted.
    #[error("transaction {0} reverted")]
    Reverted(B256),

    /// An instruction with our trade id exists on-chain with different terms. The service
    /// never settles an instruction it did not match.
    #[error("instruction {id} exists on-chain with different terms: {detail}")]
    TermsMismatch { id: B256, detail: String },

    /// The chain reported an instruction state this build does not know.
    #[error("unknown instruction state {0}")]
    UnknownState(u8),

    /// The connected chain is not the one the deployments file describes.
    #[error("connected to chain {actual}, but the deployments file is for chain {expected}")]
    WrongChain { expected: u64, actual: u64 },
}

impl ServiceError {
    /// Whether trying the same call again later could succeed.
    pub fn is_retryable(&self) -> bool {
        matches!(self, ServiceError::Transport(_))
    }
}
