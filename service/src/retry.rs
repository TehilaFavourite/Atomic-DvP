//! Retry with exponential backoff for calls to the node.

use std::future::Future;
use std::time::Duration;

use crate::error::ServiceError;

/// How often and how patiently to retry.
#[derive(Debug, Clone, Copy)]
pub struct Backoff {
    /// Total attempts, including the first.
    pub attempts: u32,
    /// Wait before the second attempt; doubled before each later one.
    pub initial: Duration,
    /// Upper bound on a single wait.
    pub max: Duration,
}

impl Default for Backoff {
    fn default() -> Self {
        Self {
            attempts: 6,
            initial: Duration::from_millis(500),
            max: Duration::from_secs(8),
        }
    }
}

impl Backoff {
    /// The wait before attempt `n + 1`, where `n` counts failed attempts so far (from 1).
    pub fn delay_after(&self, failed_attempts: u32) -> Duration {
        let doublings = failed_attempts.saturating_sub(1).min(20);
        self.initial.saturating_mul(1u32 << doublings).min(self.max)
    }
}

/// Runs `call` until it succeeds, fails with an error that is not worth retrying, or the
/// attempts run out.
///
/// Only transport errors are retried. A rejection or a revert is the node's considered
/// answer; repeating the same call would get the same answer.
///
/// Retrying is only safe because every operation the service retries is idempotent: reads
/// are, and each write is guarded on-chain (an instruction id can be proposed once and
/// settled once).
pub async fn with_backoff<T, F, Fut>(
    what: &str,
    backoff: Backoff,
    mut call: F,
) -> Result<T, ServiceError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, ServiceError>>,
{
    let mut failed = 0;
    loop {
        match call().await {
            Ok(value) => return Ok(value),
            Err(err) if err.is_retryable() && failed + 1 < backoff.attempts => {
                failed += 1;
                let delay = backoff.delay_after(failed);
                eprintln!("warn  {what}: {err}; retry {failed} in {delay:?}");
                tokio::time::sleep(delay).await;
            }
            Err(err) => return Err(err),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn fast() -> Backoff {
        Backoff {
            attempts: 4,
            initial: Duration::from_millis(1),
            max: Duration::from_millis(4),
        }
    }

    #[test]
    fn delays_double_and_are_capped() {
        let b = Backoff {
            attempts: 10,
            initial: Duration::from_millis(500),
            max: Duration::from_secs(8),
        };
        assert_eq!(b.delay_after(1), Duration::from_millis(500));
        assert_eq!(b.delay_after(2), Duration::from_secs(1));
        assert_eq!(b.delay_after(3), Duration::from_secs(2));
        assert_eq!(b.delay_after(5), Duration::from_secs(8));
        assert_eq!(b.delay_after(50), Duration::from_secs(8));
    }

    #[tokio::test]
    async fn retries_transport_errors_until_success() {
        let calls = AtomicU32::new(0);
        let result = with_backoff("test", fast(), || async {
            if calls.fetch_add(1, Ordering::SeqCst) < 2 {
                Err(ServiceError::Transport("connection refused".into()))
            } else {
                Ok(7)
            }
        })
        .await;
        assert_eq!(result.unwrap(), 7);
        assert_eq!(calls.load(Ordering::SeqCst), 3);
    }

    #[tokio::test]
    async fn gives_up_after_the_configured_attempts() {
        let calls = AtomicU32::new(0);
        let result: Result<(), _> = with_backoff("test", fast(), || async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(ServiceError::Transport("down".into()))
        })
        .await;
        assert!(matches!(result, Err(ServiceError::Transport(_))));
        assert_eq!(calls.load(Ordering::SeqCst), 4);
    }

    #[tokio::test]
    async fn does_not_retry_a_rejection() {
        let calls = AtomicU32::new(0);
        let result: Result<(), _> = with_backoff("test", fast(), || async {
            calls.fetch_add(1, Ordering::SeqCst);
            Err(ServiceError::Rejected("execution reverted".into()))
        })
        .await;
        assert!(matches!(result, Err(ServiceError::Rejected(_))));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }
}
