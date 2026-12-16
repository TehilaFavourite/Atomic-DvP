//! The reconcile loop: drive every matched trade to a final state.
//!
//! The service keeps no database. For each trade it asks the chain what state the
//! instruction is in and takes the one step that state calls for. Because the decision is a
//! function of on-chain state only, a restart, a crash between two steps, or a retry after a
//! lost response all resume from the truth instead of from a possibly stale local record.
//!
//! "Never settles twice" rests on three things, in order of strength:
//! 1. The contract: `settle` moves an instruction from `Affirmed` to `Settled` before
//!    touching the tokens, and reverts in any other state. No client can double settle.
//! 2. Trade ids are a pure function of the matched orders, and an id can be proposed once
//!    ever. The same match can never become two instructions.
//! 3. This loop only sends `settle` when the chain says `Affirmed`, so a rerun normally
//!    sends nothing at all rather than relying on a revert.

use std::future::Future;
use std::time::Duration;

use alloy::primitives::{Address, B256, U256};

use crate::error::ServiceError;
use crate::orders::Trade;
use crate::retry::{with_backoff, Backoff};

/// Effective state of an instruction, mirroring `DvP.State`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstructionState {
    None,
    Proposed,
    Affirmed,
    Settled,
    Cancelled,
    Expired,
}

impl InstructionState {
    /// Converts the contract's enum value.
    pub fn from_u8(value: u8) -> Result<Self, ServiceError> {
        Ok(match value {
            0 => Self::None,
            1 => Self::Proposed,
            2 => Self::Affirmed,
            3 => Self::Settled,
            4 => Self::Cancelled,
            5 => Self::Expired,
            other => return Err(ServiceError::UnknownState(other)),
        })
    }

    /// Whether the instruction can never change again.
    pub fn is_final(self) -> bool {
        matches!(self, Self::Settled | Self::Cancelled | Self::Expired)
    }
}

/// The economic terms of an instruction as stored on-chain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terms {
    pub seller: Address,
    pub buyer: Address,
    pub bond_amount: U256,
    pub cash_amount: U256,
}

impl Terms {
    fn of(trade: &Trade) -> Self {
        Self {
            seller: trade.seller,
            buyer: trade.buyer,
            bond_amount: trade.bond_amount,
            cash_amount: trade.cash_amount,
        }
    }
}

/// What the service needs from the chain. The real implementation is [`crate::chain::DvpClient`];
/// tests use an in-memory one that can drop responses and restart.
pub trait Ledger {
    /// Effective state of the instruction (accounts for expiry).
    fn state(&self, id: B256) -> impl Future<Output = Result<InstructionState, ServiceError>>;
    /// Stored terms of the instruction.
    fn terms(&self, id: B256) -> impl Future<Output = Result<Terms, ServiceError>>;
    /// Timestamp of the latest block.
    fn now(&self) -> impl Future<Output = Result<u64, ServiceError>>;
    /// Sends `propose` and waits for it to be mined.
    fn propose(&self, trade: &Trade, expiry: u64)
        -> impl Future<Output = Result<(), ServiceError>>;
    /// Sends `settle` and waits for it to be mined.
    fn settle(&self, id: B256) -> impl Future<Output = Result<(), ServiceError>>;
}

/// The single next step for an instruction in a given state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    /// Not on-chain yet: propose it.
    Propose,
    /// Proposed; the parties have not both affirmed. Nothing for the service to do.
    AwaitAffirmation,
    /// Both parties affirmed: submit settlement.
    Settle,
    /// Final state: nothing to do, ever.
    Done,
}

/// Maps on-chain state to the next step. Pure, so it can be tested exhaustively.
pub fn next_action(state: InstructionState) -> Action {
    match state {
        InstructionState::None => Action::Propose,
        InstructionState::Proposed => Action::AwaitAffirmation,
        InstructionState::Affirmed => Action::Settle,
        InstructionState::Settled | InstructionState::Cancelled | InstructionState::Expired => {
            Action::Done
        }
    }
}

/// Settings for the reconcile loop.
#[derive(Debug, Clone, Copy)]
pub struct Settings {
    /// How long a new instruction stays valid, in seconds.
    pub ttl_secs: u64,
    /// Pause between passes over the trades.
    pub poll: Duration,
    /// Stop after this long even if some trades are not final. `None` runs until all are.
    pub max_wait: Option<Duration>,
    pub backoff: Backoff,
}

/// Where one trade ended up when the run stopped.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub id: B256,
    pub state: InstructionState,
    /// Transactions this run sent for the trade and saw mined.
    pub proposed_now: bool,
    pub settled_now: bool,
}

/// Takes one step for one trade and returns the state observed after it.
async fn step<L: Ledger>(
    ledger: &L,
    trade: &Trade,
    settings: &Settings,
    out: &mut Outcome,
) -> Result<(), ServiceError> {
    let id = trade.id;
    let state = with_backoff("read state", settings.backoff, || ledger.state(id)).await?;
    out.state = state;

    // Whatever exists under our id must be the trade we matched. Anything else was put there
    // by someone else, and the service must not push it forward.
    if state != InstructionState::None {
        let on_chain = with_backoff("read terms", settings.backoff, || ledger.terms(id)).await?;
        let expected = Terms::of(trade);
        if on_chain != expected {
            return Err(ServiceError::TermsMismatch {
                id,
                detail: format!("expected {expected:?}, found {on_chain:?}"),
            });
        }
    }

    match next_action(state) {
        Action::Propose => {
            let now = with_backoff("read time", settings.backoff, || ledger.now()).await?;
            let expiry = now.saturating_add(settings.ttl_secs);
            match ledger.propose(trade, expiry).await {
                Ok(()) => out.proposed_now = true,
                // The send may or may not have landed. Do not resend blind: the next pass
                // reads the state and decides again.
                Err(err) => eprintln!("warn  propose {id}: {err}; will re-read state"),
            }
        }
        Action::Settle => match ledger.settle(id).await {
            Ok(()) => out.settled_now = true,
            Err(err) => eprintln!("warn  settle {id}: {err}; will re-read state"),
        },
        Action::AwaitAffirmation | Action::Done => {}
    }
    Ok(())
}

/// Drives every trade until it is final, or until `max_wait` passes.
///
/// Returns one [`Outcome`] per trade, in the order given.
pub async fn run<L: Ledger>(
    ledger: &L,
    trades: &[Trade],
    settings: Settings,
) -> Result<Vec<Outcome>, ServiceError> {
    let mut outcomes: Vec<Outcome> = trades
        .iter()
        .map(|t| Outcome {
            id: t.id,
            state: InstructionState::None,
            proposed_now: false,
            settled_now: false,
        })
        .collect();
    // What the log last reported for each trade; `None` until the first read.
    let mut reported: Vec<Option<InstructionState>> = vec![None; trades.len()];
    let started = tokio::time::Instant::now();

    loop {
        for ((trade, out), seen) in trades
            .iter()
            .zip(outcomes.iter_mut())
            .zip(reported.iter_mut())
        {
            if out.state.is_final() {
                continue;
            }
            step(ledger, trade, &settings, out).await?;
            // Re-read after acting so the log and the outcome show the result, not the intent.
            if !out.state.is_final() {
                out.state =
                    with_backoff("read state", settings.backoff, || ledger.state(trade.id)).await?;
            }
            if *seen != Some(out.state) {
                println!(
                    "info  {} {}/{}: {:?}",
                    trade.id, trade.sell_order, trade.buy_order, out.state
                );
                *seen = Some(out.state);
            }
        }
        if outcomes.iter().all(|o| o.state.is_final()) {
            return Ok(outcomes);
        }
        if settings
            .max_wait
            .is_some_and(|limit| started.elapsed() >= limit)
        {
            return Ok(outcomes);
        }
        tokio::time::sleep(settings.poll).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::orders::trade_id;
    use std::cell::{Cell, RefCell};
    use std::collections::HashMap;

    struct Stored {
        terms: Terms,
        state: InstructionState,
    }

    /// An in-memory stand-in for the DvP contract with the same guards, plus switches to
    /// simulate a response lost after the transaction was mined and a node that is down.
    #[derive(Default)]
    struct FakeLedger {
        instructions: RefCell<HashMap<B256, Stored>>,
        /// Number of times each leg pair actually moved, per id.
        settlements: RefCell<HashMap<B256, u32>>,
        settle_sends: Cell<u32>,
        propose_sends: Cell<u32>,
        /// The next N writes take effect but report a transport error.
        lose_responses: Cell<u32>,
        /// The next N reads fail with a transport error.
        fail_reads: Cell<u32>,
        /// Affirm automatically as soon as an instruction is proposed.
        auto_affirm: Cell<bool>,
    }

    impl FakeLedger {
        fn read_guard(&self) -> Result<(), ServiceError> {
            if self.fail_reads.get() > 0 {
                self.fail_reads.set(self.fail_reads.get() - 1);
                return Err(ServiceError::Transport("connection refused".into()));
            }
            Ok(())
        }
        fn write_result(&self) -> Result<(), ServiceError> {
            if self.lose_responses.get() > 0 {
                self.lose_responses.set(self.lose_responses.get() - 1);
                return Err(ServiceError::Transport("response lost".into()));
            }
            Ok(())
        }
        fn set_state(&self, id: B256, state: InstructionState) {
            if let Some(ins) = self.instructions.borrow_mut().get_mut(&id) {
                ins.state = state;
            }
        }
        fn settled_count(&self, id: B256) -> u32 {
            self.settlements.borrow().get(&id).copied().unwrap_or(0)
        }
    }

    impl Ledger for FakeLedger {
        async fn state(&self, id: B256) -> Result<InstructionState, ServiceError> {
            self.read_guard()?;
            Ok(self
                .instructions
                .borrow()
                .get(&id)
                .map_or(InstructionState::None, |i| i.state))
        }
        async fn terms(&self, id: B256) -> Result<Terms, ServiceError> {
            self.read_guard()?;
            self.instructions
                .borrow()
                .get(&id)
                .map(|i| i.terms.clone())
                .ok_or(ServiceError::Rejected("no instruction".into()))
        }
        async fn now(&self) -> Result<u64, ServiceError> {
            self.read_guard()?;
            Ok(1_000)
        }
        async fn propose(&self, trade: &Trade, _expiry: u64) -> Result<(), ServiceError> {
            self.propose_sends.set(self.propose_sends.get() + 1);
            let mut map = self.instructions.borrow_mut();
            if map.contains_key(&trade.id) {
                return Err(ServiceError::Rejected("InstructionExists".into()));
            }
            let state = if self.auto_affirm.get() {
                InstructionState::Affirmed
            } else {
                InstructionState::Proposed
            };
            map.insert(
                trade.id,
                Stored {
                    terms: Terms::of(trade),
                    state,
                },
            );
            drop(map);
            self.write_result()
        }
        async fn settle(&self, id: B256) -> Result<(), ServiceError> {
            self.settle_sends.set(self.settle_sends.get() + 1);
            let mut map = self.instructions.borrow_mut();
            match map.get_mut(&id) {
                Some(ins) if ins.state == InstructionState::Affirmed => {
                    ins.state = InstructionState::Settled
                }
                _ => return Err(ServiceError::Rejected("WrongState".into())),
            }
            drop(map);
            *self.settlements.borrow_mut().entry(id).or_insert(0) += 1;
            self.write_result()
        }
    }

    fn trade(n: u8) -> Trade {
        let (s, b) = (format!("s{n}"), format!("b{n}"));
        Trade {
            id: trade_id(&s, &b),
            sell_order: s,
            buy_order: b,
            seller: Address::repeat_byte(1),
            buyer: Address::repeat_byte(2),
            bond_amount: U256::from(10),
            cash_amount: U256::from(98500),
        }
    }

    fn settings(max_wait_ms: u64) -> Settings {
        Settings {
            ttl_secs: 600,
            poll: Duration::from_millis(1),
            max_wait: Some(Duration::from_millis(max_wait_ms)),
            backoff: Backoff {
                attempts: 4,
                initial: Duration::from_millis(1),
                max: Duration::from_millis(2),
            },
        }
    }

    #[test]
    fn next_action_covers_every_state() {
        assert_eq!(next_action(InstructionState::None), Action::Propose);
        assert_eq!(
            next_action(InstructionState::Proposed),
            Action::AwaitAffirmation
        );
        assert_eq!(next_action(InstructionState::Affirmed), Action::Settle);
        for done in [
            InstructionState::Settled,
            InstructionState::Cancelled,
            InstructionState::Expired,
        ] {
            assert_eq!(next_action(done), Action::Done);
            assert!(done.is_final());
        }
    }

    #[test]
    fn state_values_match_the_contract_enum() {
        let expected = [
            InstructionState::None,
            InstructionState::Proposed,
            InstructionState::Affirmed,
            InstructionState::Settled,
            InstructionState::Cancelled,
            InstructionState::Expired,
        ];
        for (value, state) in expected.into_iter().enumerate() {
            assert_eq!(InstructionState::from_u8(value as u8).unwrap(), state);
        }
        assert!(matches!(
            InstructionState::from_u8(6),
            Err(ServiceError::UnknownState(6))
        ));
    }

    #[tokio::test]
    async fn proposes_then_waits_for_the_parties() {
        let ledger = FakeLedger::default();
        let trades = [trade(1)];
        let out = run(&ledger, &trades, settings(20)).await.unwrap();
        assert_eq!(out[0].state, InstructionState::Proposed);
        assert!(out[0].proposed_now);
        assert_eq!(ledger.propose_sends.get(), 1, "waiting must not re-propose");
        assert_eq!(
            ledger.settle_sends.get(),
            0,
            "must not settle before both affirm"
        );
    }

    #[tokio::test]
    async fn settles_once_affirmed_and_a_rerun_sends_nothing() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        let trades = [trade(1), trade(2)];

        let first = run(&ledger, &trades, settings(200)).await.unwrap();
        assert!(first
            .iter()
            .all(|o| o.state == InstructionState::Settled && o.settled_now));

        // A restart: same orders, fresh process, nothing remembered.
        let second = run(&ledger, &trades, settings(200)).await.unwrap();
        assert!(second
            .iter()
            .all(|o| o.state == InstructionState::Settled && !o.settled_now && !o.proposed_now));
        assert_eq!(
            ledger.settle_sends.get(),
            2,
            "the rerun sent no settle at all"
        );
        assert_eq!(ledger.propose_sends.get(), 2);
        for t in &trades {
            assert_eq!(ledger.settled_count(t.id), 1);
        }
    }

    #[tokio::test]
    async fn restart_between_propose_and_settle_resumes_without_duplicating() {
        let ledger = FakeLedger::default();
        let trades = [trade(1)];
        run(&ledger, &trades, settings(10)).await.unwrap();
        ledger.set_state(trades[0].id, InstructionState::Affirmed);

        let out = run(&ledger, &trades, settings(200)).await.unwrap();
        assert_eq!(out[0].state, InstructionState::Settled);
        assert!(!out[0].proposed_now);
        assert_eq!(ledger.propose_sends.get(), 1);
        assert_eq!(ledger.settled_count(trades[0].id), 1);
    }

    #[tokio::test]
    async fn a_lost_settle_response_does_not_cause_a_second_settlement() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        let trades = [trade(1)];
        // Propose's response is delivered; settle's is lost after it was mined.
        run(
            &ledger,
            &trades,
            Settings {
                max_wait: Some(Duration::ZERO),
                ..settings(0)
            },
        )
        .await
        .unwrap();
        ledger.lose_responses.set(1);

        let out = run(&ledger, &trades, settings(200)).await.unwrap();
        assert_eq!(out[0].state, InstructionState::Settled);
        assert_eq!(
            ledger.settle_sends.get(),
            1,
            "state was re-read instead of resending"
        );
        assert_eq!(ledger.settled_count(trades[0].id), 1);
    }

    #[tokio::test]
    async fn a_lost_propose_response_does_not_cause_a_second_proposal() {
        let ledger = FakeLedger::default();
        ledger.lose_responses.set(1);
        let trades = [trade(1)];
        let out = run(&ledger, &trades, settings(20)).await.unwrap();
        assert_eq!(out[0].state, InstructionState::Proposed);
        assert_eq!(ledger.propose_sends.get(), 1);
    }

    #[tokio::test]
    async fn read_failures_are_retried_with_backoff() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        ledger.fail_reads.set(3);
        let trades = [trade(1)];
        let out = run(&ledger, &trades, settings(200)).await.unwrap();
        assert_eq!(out[0].state, InstructionState::Settled);
        assert_eq!(ledger.settled_count(trades[0].id), 1);
    }

    #[tokio::test]
    async fn a_node_that_stays_down_is_an_error_not_a_hang() {
        let ledger = FakeLedger::default();
        ledger.fail_reads.set(u32::MAX);
        let result = run(&ledger, &[trade(1)], settings(200)).await;
        assert!(matches!(result, Err(ServiceError::Transport(_))));
        assert_eq!(ledger.propose_sends.get(), 0);
    }

    #[tokio::test]
    async fn cancelled_and_expired_instructions_are_left_alone() {
        for dead in [InstructionState::Cancelled, InstructionState::Expired] {
            let ledger = FakeLedger::default();
            let trades = [trade(1)];
            run(&ledger, &trades, settings(5)).await.unwrap();
            ledger.set_state(trades[0].id, dead);

            let out = run(&ledger, &trades, settings(50)).await.unwrap();
            assert_eq!(out[0].state, dead);
            assert_eq!(
                ledger.propose_sends.get(),
                1,
                "a dead instruction is never re-proposed"
            );
            assert_eq!(ledger.settle_sends.get(), 0);
        }
    }

    #[tokio::test]
    async fn refuses_an_instruction_with_our_id_but_different_terms() {
        let ledger = FakeLedger::default();
        let ours = trade(1);
        // Someone else got there first with the same id and a worse price for the seller.
        let mut theirs = Terms::of(&ours);
        theirs.cash_amount = U256::from(1);
        ledger.instructions.borrow_mut().insert(
            ours.id,
            Stored {
                terms: theirs,
                state: InstructionState::Affirmed,
            },
        );

        let result = run(&ledger, &[ours], settings(50)).await;
        assert!(matches!(result, Err(ServiceError::TermsMismatch { .. })));
        assert_eq!(ledger.settle_sends.get(), 0);
    }
}
