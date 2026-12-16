//! The reconcile loop: drive every matched trade to a final state.
//!
//! The service keeps no database. For each trade it asks the chain what state the
//! instruction is in and takes the one step that state calls for. Because the decision is a
//! function of on-chain state only, a restart, a crash between two steps, or a retry after a
//! lost response all resume from the truth instead of from a possibly stale local record.
//!
//! "Never settles twice" rests on four things, in order of strength:
//! 1. The contract: `settle` moves an instruction from `Affirmed` to `Settled` before
//!    touching the tokens, and reverts in any other state. No client can double settle.
//! 2. The contract again: an order id can back one instruction, ever. However the orders
//!    file is reordered or edited between runs, an order that has been used cannot be
//!    matched into a second instruction.
//! 3. Trade ids are a pure function of the two order ids, and an instruction id can be
//!    proposed once ever. The same match can never become two instructions.
//! 4. [`plan`] reads which orders are already used before matching, and the loop only sends
//!    `settle` when the chain says `Affirmed`, so a rerun normally sends nothing at all
//!    rather than relying on a revert.

use std::future::Future;
use std::time::Duration;

use alloy::primitives::{Address, B256, U256};

use crate::error::ServiceError;
use crate::orders::{self, Order, Side, Trade};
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
    /// The instruction `order` was used for, or `None` if the order has never been used.
    fn order_instruction(
        &self,
        order: B256,
    ) -> impl Future<Output = Result<Option<B256>, ServiceError>>;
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
    /// One of the trade's orders was used by another instruction before this trade could be
    /// proposed. The trade is dropped; it can never be proposed.
    pub order_spent: bool,
}

impl Outcome {
    /// Whether the service has nothing more to do for this trade, ever.
    pub fn is_done(&self) -> bool {
        self.state.is_final() || self.order_spent
    }
}

/// Decides which trades this run is responsible for.
///
/// The chain, not the orders file, records which orders have been used:
/// - an order the contract has never seen is free, and free orders are matched with each
///   other;
/// - a sell and a buy order that the contract shows backing the same instruction, where that
///   instruction is the one this service would have created for the pair, are a trade to
///   carry on with (this is how a restart resumes);
/// - any other used order is left out. It has had its one instruction.
///
/// So the file can be reordered, and orders can be added, removed or changed between runs,
/// without an order ever reaching a second instruction.
pub async fn plan<L: Ledger>(
    ledger: &L,
    orders: &[Order],
    backoff: Backoff,
) -> Result<Vec<Trade>, ServiceError> {
    let mut used_by = Vec::with_capacity(orders.len());
    for order in orders {
        let used = with_backoff("read order", backoff, || ledger.order_instruction(order.id));
        used_by.push(used.await?);
    }

    let mut trades = Vec::new();
    let mut resumed = vec![false; orders.len()];
    for (s, sell) in orders.iter().enumerate() {
        let (Side::Sell, Some(instruction)) = (sell.side, used_by[s]) else {
            continue;
        };
        let partner = orders.iter().enumerate().find(|(b, buy)| {
            buy.side == Side::Buy
                && used_by[*b] == Some(instruction)
                && orders::trade_id(sell.id, buy.id) == instruction
        });
        if let Some((b, buy)) = partner {
            if let Some(trade) = orders::pair(sell, buy) {
                resumed[s] = true;
                resumed[b] = true;
                trades.push(trade);
            }
        }
    }
    for (i, order) in orders.iter().enumerate() {
        if let (Some(instruction), false) = (used_by[i], resumed[i]) {
            println!(
                "info  order {} ({}) already used by instruction {instruction}; left out",
                order.id, order.label
            );
        }
    }

    let free: Vec<Order> = orders
        .iter()
        .zip(&used_by)
        .filter(|(_, used)| used.is_none())
        .map(|(order, _)| order.clone())
        .collect();
    trades.extend(orders::match_orders(&free));
    Ok(trades)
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
            // An order can be used between planning and now, by another instruction. The
            // contract would reject the proposal; asking first avoids sending it, and marks
            // the trade as dropped so the loop does not try again.
            for order in [trade.sell_order, trade.buy_order] {
                let used = with_backoff("read order", settings.backoff, || {
                    ledger.order_instruction(order)
                });
                if let Some(other) = used.await? {
                    println!("info  {id}: order {order} is already used by instruction {other}; trade dropped");
                    out.order_spent = true;
                    return Ok(());
                }
            }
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
            order_spent: false,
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
            if out.is_done() {
                continue;
            }
            step(ledger, trade, &settings, out).await?;
            // Re-read after acting so the log and the outcome show the result, not the intent.
            if !out.is_done() {
                out.state =
                    with_backoff("read state", settings.backoff, || ledger.state(trade.id)).await?;
            }
            if *seen != Some(out.state) {
                println!(
                    "info  {} {}/{}: {:?}",
                    trade.id, trade.sell_label, trade.buy_label, out.state
                );
                *seen = Some(out.state);
            }
        }
        if outcomes.iter().all(Outcome::is_done) {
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
    use crate::orders::tests::input;
    use crate::orders::{load, OrderInput};
    use std::cell::{Cell, RefCell};
    use std::collections::HashMap;

    struct Stored {
        terms: Terms,
        state: InstructionState,
        sell_order: B256,
        buy_order: B256,
    }

    /// An in-memory stand-in for the DvP contract with the same guards, plus switches to
    /// simulate a response lost after the transaction was mined and a node that is down.
    #[derive(Default)]
    struct FakeLedger {
        instructions: RefCell<HashMap<B256, Stored>>,
        /// Mirrors `DvP.instructionOfOrder`.
        order_used: RefCell<HashMap<B256, B256>>,
        /// Number of times both legs actually moved, per instruction id.
        settlements: RefCell<HashMap<B256, u32>>,
        /// Number of settlements each order took part in.
        order_fills: RefCell<HashMap<B256, u32>>,
        settle_sends: Cell<u32>,
        propose_sends: Cell<u32>,
        /// Proposals the ledger had to refuse. The service should never cause one.
        rejected_proposals: Cell<u32>,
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
        fn fills(&self, order: B256) -> u32 {
            self.order_fills.borrow().get(&order).copied().unwrap_or(0)
        }
        fn instruction_count(&self) -> usize {
            self.instructions.borrow().len()
        }
        fn ids_in_state(&self, state: InstructionState) -> Vec<B256> {
            let map = self.instructions.borrow();
            let mut ids: Vec<B256> = map
                .iter()
                .filter(|(_, i)| i.state == state)
                .map(|(id, _)| *id)
                .collect();
            ids.sort();
            ids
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
        async fn order_instruction(&self, order: B256) -> Result<Option<B256>, ServiceError> {
            self.read_guard()?;
            Ok(self.order_used.borrow().get(&order).copied())
        }
        async fn now(&self) -> Result<u64, ServiceError> {
            self.read_guard()?;
            Ok(1_000)
        }
        async fn propose(&self, trade: &Trade, _expiry: u64) -> Result<(), ServiceError> {
            self.propose_sends.set(self.propose_sends.get() + 1);
            let mut map = self.instructions.borrow_mut();
            let mut used = self.order_used.borrow_mut();
            let reject = |why: &str| {
                self.rejected_proposals
                    .set(self.rejected_proposals.get() + 1);
                Err(ServiceError::Rejected(why.into()))
            };
            if map.contains_key(&trade.id) {
                return reject("InstructionExists");
            }
            if used.contains_key(&trade.sell_order)
                || used.contains_key(&trade.buy_order)
                || trade.sell_order == trade.buy_order
            {
                return reject("OrderAlreadyUsed");
            }
            used.insert(trade.sell_order, trade.id);
            used.insert(trade.buy_order, trade.id);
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
                    sell_order: trade.sell_order,
                    buy_order: trade.buy_order,
                },
            );
            self.write_result()
        }
        async fn settle(&self, id: B256) -> Result<(), ServiceError> {
            self.settle_sends.set(self.settle_sends.get() + 1);
            let mut map = self.instructions.borrow_mut();
            let (sell_order, buy_order) = match map.get_mut(&id) {
                Some(ins) if ins.state == InstructionState::Affirmed => {
                    ins.state = InstructionState::Settled;
                    (ins.sell_order, ins.buy_order)
                }
                _ => return Err(ServiceError::Rejected("WrongState".into())),
            };
            *self.settlements.borrow_mut().entry(id).or_insert(0) += 1;
            for order in [sell_order, buy_order] {
                *self.order_fills.borrow_mut().entry(order).or_insert(0) += 1;
            }
            self.write_result()
        }
    }

    /// A crossing sell (account 1) and buy (account 2) for 10 bonds; `n` makes them unique.
    fn crossing_pair(n: u8) -> [OrderInput; 2] {
        [
            input(Side::Sell, 1, 10, 9850, n),
            input(Side::Buy, 2, 10, 9900, n),
        ]
    }

    fn trade(n: u8) -> Trade {
        let orders = load(&crossing_pair(n)).unwrap();
        orders::pair(&orders[0], &orders[1]).unwrap()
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

    /// One whole run of the service over an orders file: load, plan, reconcile.
    async fn service_run(
        ledger: &FakeLedger,
        file: &[OrderInput],
        max_wait_ms: u64,
    ) -> Vec<Outcome> {
        let orders = load(file).unwrap();
        let s = settings(max_wait_ms);
        let trades = plan(ledger, &orders, s.backoff).await.unwrap();
        run(ledger, &trades, s).await.unwrap()
    }

    fn id_of(order: &OrderInput) -> B256 {
        Order::from(order).id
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
        let file = crossing_pair(1);
        let first = service_run(&ledger, &file, 10).await;
        assert_eq!(first[0].state, InstructionState::Proposed);
        ledger.set_state(first[0].id, InstructionState::Affirmed);

        // The restart finds both orders used by one instruction and carries on with it.
        let out = service_run(&ledger, &file, 200).await;
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].state, InstructionState::Settled);
        assert!(!out[0].proposed_now);
        assert_eq!(ledger.propose_sends.get(), 1);
        assert_eq!(ledger.settled_count(first[0].id), 1);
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
        assert_eq!(ledger.rejected_proposals.get(), 0);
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

        let orders = load(&crossing_pair(1)).unwrap();
        let planned = plan(&ledger, &orders, settings(0).backoff).await;
        assert!(
            matches!(planned, Err(ServiceError::Transport(_))),
            "planning needs the chain too"
        );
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
                sell_order: ours.sell_order,
                buy_order: ours.buy_order,
            },
        );

        let result = run(&ledger, &[ours], settings(50)).await;
        assert!(matches!(result, Err(ServiceError::TermsMismatch { .. })));
        assert_eq!(ledger.settle_sends.get(), 0);
    }

    // --- the orders file changes between runs ------------------------------------------------

    #[tokio::test]
    async fn reordering_the_file_between_runs_changes_nothing() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        // Three sells and three buys that all cross each other, so position could matter.
        let mut file: Vec<OrderInput> = (1..=3).flat_map(crossing_pair).collect();
        let first = service_run(&ledger, &file, 200).await;
        assert_eq!(first.len(), 3);
        assert!(first.iter().all(|o| o.state == InstructionState::Settled));

        for round in 0..6 {
            file.rotate_left(1);
            if round % 2 == 0 {
                file.reverse();
            }
            let again = service_run(&ledger, &file, 200).await;
            assert_eq!(again.len(), 3, "the same three trades, recognised as done");
            assert!(again.iter().all(|o| o.state == InstructionState::Settled
                && !o.proposed_now
                && !o.settled_now));
        }
        assert_eq!(ledger.propose_sends.get(), 3);
        assert_eq!(ledger.settle_sends.get(), 3);
        assert_eq!(ledger.instruction_count(), 3);
        for order in &file {
            assert_eq!(ledger.fills(id_of(order)), 1);
        }
    }

    #[tokio::test]
    async fn replacing_the_counter_order_does_not_fill_a_settled_order_again() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        let [sell, buy] = crossing_pair(1);
        service_run(&ledger, &[sell.clone(), buy.clone()], 200).await;
        assert_eq!(ledger.fills(id_of(&sell)), 1);

        // The buy is deleted and a new buy on the same terms appears. Matching by position
        // or by pair would now put the settled sell together with the new buy.
        let new_buy = input(Side::Buy, 2, 10, 9900, 99);
        let out = service_run(&ledger, &[new_buy.clone(), sell.clone()], 200).await;
        assert!(
            out.is_empty(),
            "the sell is spent, so the new buy has nothing to match"
        );
        assert_eq!(ledger.propose_sends.get(), 1);
        assert_eq!(
            ledger.rejected_proposals.get(),
            0,
            "the service did not even try"
        );
        assert_eq!(ledger.fills(id_of(&sell)), 1);
        assert_eq!(ledger.fills(id_of(&new_buy)), 0);
    }

    #[tokio::test]
    async fn editing_a_settled_order_does_not_fill_the_original_again() {
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        let [sell, buy] = crossing_pair(1);
        service_run(&ledger, &[sell.clone(), buy.clone()], 200).await;

        // Each field of the sell is edited in turn, keeping its nonce. The edited order has
        // a new id, but its old counter-order is spent, so nothing new can be proposed.
        let mut cheaper = sell.clone();
        cheaper.price -= 1;
        let mut other_account = sell.clone();
        other_account.account = Address::repeat_byte(9);
        for edited in [cheaper, other_account] {
            assert_ne!(id_of(&edited), id_of(&sell));
            let out = service_run(&ledger, &[edited.clone(), buy.clone()], 200).await;
            assert!(out.is_empty());
        }
        let mut bigger = sell.clone();
        bigger.quantity += 5;
        let mut bigger_buy = buy.clone();
        bigger_buy.quantity += 5;
        // Both sides edited the same way: these are two new orders and they do match, as a
        // new instruction that needs the parties to affirm again. The originals stay at one.
        let out = service_run(
            &ledger,
            &[
                bigger.clone(),
                bigger_buy.clone(),
                sell.clone(),
                buy.clone(),
            ],
            200,
        )
        .await;
        assert_eq!(out.len(), 2, "the old trade (done) and the new one");
        assert_eq!(ledger.fills(id_of(&sell)), 1);
        assert_eq!(ledger.fills(id_of(&buy)), 1);
        assert_eq!(ledger.fills(id_of(&bigger)), 1);
        assert_eq!(ledger.rejected_proposals.get(), 0);
    }

    #[tokio::test]
    async fn the_orders_of_a_cancelled_trade_are_not_matched_again() {
        let ledger = FakeLedger::default();
        let [sell, buy] = crossing_pair(1);
        let first = service_run(&ledger, &[sell.clone(), buy.clone()], 5).await;
        ledger.set_state(first[0].id, InstructionState::Cancelled);

        ledger.auto_affirm.set(true);
        let another_buy = input(Side::Buy, 3, 10, 9900, 50);
        let out = service_run(&ledger, &[sell.clone(), another_buy, buy.clone()], 100).await;
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].state, InstructionState::Cancelled);
        assert_eq!(
            ledger.propose_sends.get(),
            1,
            "a cancelled order is spent; the seller places a new one"
        );
        assert_eq!(ledger.fills(id_of(&sell)), 0);
    }

    #[tokio::test]
    async fn an_order_used_after_planning_drops_the_trade_without_sending() {
        let ledger = FakeLedger::default();
        let orders = load(&crossing_pair(1)).unwrap();
        let s = settings(50);
        let trades = plan(&ledger, &orders, s.backoff).await.unwrap();
        assert_eq!(trades.len(), 1);
        // Between planning and proposing, another instruction takes the buy order.
        ledger
            .order_used
            .borrow_mut()
            .insert(trades[0].buy_order, B256::repeat_byte(0xee));

        let out = run(
            &ledger,
            &trades,
            Settings {
                max_wait: None,
                ..s
            },
        )
        .await
        .unwrap();
        assert!(out[0].order_spent && out[0].is_done());
        assert_eq!(out[0].state, InstructionState::None);
        assert_eq!(ledger.propose_sends.get(), 0);
    }

    #[tokio::test]
    async fn the_ledger_refuses_a_second_instruction_even_if_the_service_asked() {
        // The service's planning is a courtesy. This checks the guard it stands on, using a
        // trade built by hand that pairs a settled sell with a fresh buy.
        let ledger = FakeLedger::default();
        ledger.auto_affirm.set(true);
        let [sell, buy] = crossing_pair(1);
        service_run(&ledger, &[sell.clone(), buy], 200).await;

        let orders = load(&[sell.clone(), input(Side::Buy, 2, 10, 9900, 77)]).unwrap();
        let forged = orders::pair(&orders[0], &orders[1]).unwrap();
        assert!(matches!(
            ledger.propose(&forged, 2_000).await,
            Err(ServiceError::Rejected(_))
        ));
        assert_eq!(ledger.instruction_count(), 1);
        assert_eq!(ledger.fills(id_of(&sell)), 1);
    }

    /// Small deterministic generator, so the test needs no extra crate and always replays.
    struct Lcg(u64);
    impl Lcg {
        fn next(&mut self, bound: u64) -> u64 {
            self.0 = self
                .0
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (self.0 >> 33) % bound
        }
    }

    #[tokio::test]
    async fn no_order_fills_twice_however_the_file_is_reordered_and_edited() {
        for seed in 1..=20u64 {
            let mut rng = Lcg(seed);
            let ledger = FakeLedger::default();
            let mut next_nonce = 0u64;
            let mut fresh = |rng: &mut Lcg| {
                next_nonce += 1;
                let side = if rng.next(2) == 0 {
                    Side::Sell
                } else {
                    Side::Buy
                };
                OrderInput {
                    label: None,
                    side,
                    account: Address::repeat_byte(1 + rng.next(4) as u8),
                    quantity: 1 + rng.next(3),
                    price: 9800 + 50 * rng.next(3),
                    nonce: B256::left_padding_from(&next_nonce.to_be_bytes()),
                }
            };
            let mut file: Vec<OrderInput> = (0..8).map(|_| fresh(&mut rng)).collect();
            // Every order id that ever appeared in the file, with its quantity.
            let mut ever: HashMap<B256, u64> = HashMap::new();

            for _round in 0..60 {
                // Change the file: reorder it, then add, delete or edit an order.
                let len = file.len();
                if len > 1 {
                    file.rotate_left(rng.next(len as u64) as usize);
                    let (a, b) = (rng.next(len as u64) as usize, rng.next(len as u64) as usize);
                    file.swap(a, b);
                }
                match rng.next(5) {
                    0 | 1 => file.push(fresh(&mut rng)),
                    2 if len > 2 => {
                        file.remove(rng.next(len as u64) as usize);
                    }
                    3 if len > 0 => {
                        // Edit in place, keeping the nonce.
                        let order = &mut file[rng.next(len as u64) as usize];
                        match rng.next(3) {
                            0 => order.price = 9800 + 50 * rng.next(3),
                            1 => order.quantity = 1 + rng.next(3),
                            _ => order.account = Address::repeat_byte(1 + rng.next(4) as u8),
                        }
                    }
                    _ => {}
                }
                // An edit can recreate an earlier version of an order; drop exact repeats.
                let mut seen = std::collections::HashSet::new();
                file.retain(|o| seen.insert(id_of(o)));
                for order in &file {
                    ever.insert(id_of(order), order.quantity);
                }

                // The parties act on what is waiting: affirm, cancel, or do nothing.
                for id in ledger.ids_in_state(InstructionState::Proposed) {
                    match rng.next(3) {
                        0 => ledger.set_state(id, InstructionState::Affirmed),
                        1 => ledger.set_state(id, InstructionState::Cancelled),
                        _ => {}
                    }
                }
                ledger.auto_affirm.set(rng.next(2) == 0);

                // One service run: a single pass, like a process that starts and is stopped.
                let orders = load(&file).unwrap();
                let s = Settings {
                    max_wait: Some(Duration::ZERO),
                    ..settings(0)
                };
                let trades = plan(&ledger, &orders, s.backoff).await.unwrap();
                run(&ledger, &trades, s).await.unwrap();

                for order in ever.keys() {
                    assert!(
                        ledger.fills(*order) <= 1,
                        "seed {seed}: order {order} filled twice"
                    );
                }
                assert_eq!(
                    ledger.rejected_proposals.get(),
                    0,
                    "seed {seed}: the service proposed a spent order"
                );
            }

            // The campaign must have done real work, or the assertions above prove nothing.
            let settled: u32 = ledger.settlements.borrow().values().sum();
            assert!(settled >= 3, "seed {seed}: only {settled} settlements");
            assert!(ledger.settlements.borrow().values().all(|n| *n == 1));
            // Each instruction consumed two orders, and no order belongs to two instructions.
            assert_eq!(
                ledger.order_used.borrow().len(),
                2 * ledger.instruction_count()
            );
        }
    }
}
