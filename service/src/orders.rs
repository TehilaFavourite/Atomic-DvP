//! Orders and the matching rule.
//!
//! Matching is deliberately simple. It is a pure function of the order list, so the same
//! orders always produce the same trades with the same ids, on every run and after every
//! restart. That determinism is the off-chain half of the service's idempotency.

use std::collections::HashSet;

use alloy::primitives::{keccak256, Address, B256, U256};
use serde::Deserialize;

use crate::error::ServiceError;

/// Domain separator for trade ids, so they cannot collide with ids made by anything else.
const TRADE_ID_DOMAIN: &[u8] = b"atomic-dvp/trade/v1";

/// Which side of the market an order is on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Side {
    Buy,
    Sell,
}

/// One order, as read from the orders file.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Order {
    /// Unique order reference.
    pub id: String,
    pub side: Side,
    /// The account that will deliver bonds (sell) or pay cash (buy).
    pub account: Address,
    /// Number of bonds.
    pub quantity: u64,
    /// Limit price per bond, in minor units (pence).
    pub price: u64,
}

/// A matched pair of orders: one settlement instruction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Trade {
    /// Instruction id on the DvP contract.
    pub id: B256,
    pub sell_order: String,
    pub buy_order: String,
    pub seller: Address,
    pub buyer: Address,
    pub bond_amount: U256,
    pub cash_amount: U256,
}

/// The instruction id for a matched pair of orders.
///
/// `keccak256(domain || 0x00 || sell id || 0x00 || buy id)`. Order ids cannot contain a zero
/// byte (checked by [`validate`]), so two different pairs can never hash the same input.
pub fn trade_id(sell_order: &str, buy_order: &str) -> B256 {
    let mut preimage =
        Vec::with_capacity(TRADE_ID_DOMAIN.len() + sell_order.len() + buy_order.len() + 2);
    preimage.extend_from_slice(TRADE_ID_DOMAIN);
    preimage.push(0);
    preimage.extend_from_slice(sell_order.as_bytes());
    preimage.push(0);
    preimage.extend_from_slice(buy_order.as_bytes());
    keccak256(&preimage)
}

/// Rejects order lists the matcher cannot treat safely.
pub fn validate(orders: &[Order]) -> Result<(), ServiceError> {
    let mut seen = HashSet::new();
    for order in orders {
        let invalid = |reason: &str| ServiceError::InvalidOrder {
            id: order.id.clone(),
            reason: reason.to_string(),
        };
        if order.id.is_empty() {
            return Err(invalid("empty id"));
        }
        if order.id.contains('\0') {
            return Err(invalid("id contains a zero byte"));
        }
        if !seen.insert(order.id.as_str()) {
            return Err(invalid("duplicate id"));
        }
        if order.quantity == 0 {
            return Err(invalid("zero quantity"));
        }
        if order.price == 0 {
            return Err(invalid("zero price"));
        }
        if order.account == Address::ZERO {
            return Err(invalid("zero account"));
        }
    }
    Ok(())
}

/// Matches buy orders against sell orders.
///
/// Rule: take buy orders in file order. For each, walk the sell orders in file order and fill
/// against every sell whose price is at or below the buy's limit, until the buy is filled.
/// The trade executes at the sell order's price. An account never trades with itself.
/// Orders can be partly filled; a (sell, buy) pair produces at most one trade.
pub fn match_orders(orders: &[Order]) -> Result<Vec<Trade>, ServiceError> {
    validate(orders)?;
    let mut remaining: Vec<u64> = orders.iter().map(|o| o.quantity).collect();
    let mut trades = Vec::new();

    for (b, buy) in orders
        .iter()
        .enumerate()
        .filter(|(_, o)| o.side == Side::Buy)
    {
        for (s, sell) in orders
            .iter()
            .enumerate()
            .filter(|(_, o)| o.side == Side::Sell)
        {
            if remaining[b] == 0 {
                break;
            }
            if remaining[s] == 0 || sell.price > buy.price || sell.account == buy.account {
                continue;
            }
            let quantity = remaining[b].min(remaining[s]);
            remaining[b] -= quantity;
            remaining[s] -= quantity;
            trades.push(Trade {
                id: trade_id(&sell.id, &buy.id),
                sell_order: sell.id.clone(),
                buy_order: buy.id.clone(),
                seller: sell.account,
                buyer: buy.account,
                bond_amount: U256::from(quantity),
                // u64 * u64 always fits in U256.
                cash_amount: U256::from(quantity) * U256::from(sell.price),
            });
        }
    }
    Ok(trades)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn addr(n: u8) -> Address {
        Address::repeat_byte(n)
    }

    fn order(id: &str, side: Side, account: u8, quantity: u64, price: u64) -> Order {
        Order {
            id: id.to_string(),
            side,
            account: addr(account),
            quantity,
            price,
        }
    }

    #[test]
    fn matches_a_crossing_pair_at_the_sell_price() {
        let orders = [
            order("s1", Side::Sell, 1, 10, 9850),
            order("b1", Side::Buy, 2, 10, 9900),
        ];
        let trades = match_orders(&orders).unwrap();
        assert_eq!(trades.len(), 1);
        assert_eq!(trades[0].seller, addr(1));
        assert_eq!(trades[0].buyer, addr(2));
        assert_eq!(trades[0].bond_amount, U256::from(10));
        assert_eq!(trades[0].cash_amount, U256::from(10 * 9850));
        assert_eq!(trades[0].id, trade_id("s1", "b1"));
    }

    #[test]
    fn does_not_match_when_prices_do_not_cross() {
        let orders = [
            order("s1", Side::Sell, 1, 10, 10000),
            order("b1", Side::Buy, 2, 10, 9999),
        ];
        assert!(match_orders(&orders).unwrap().is_empty());
    }

    #[test]
    fn partial_fills_span_several_sell_orders() {
        let orders = [
            order("s1", Side::Sell, 1, 4, 9800),
            order("s2", Side::Sell, 3, 10, 9900),
            order("b1", Side::Buy, 2, 7, 9900),
        ];
        let trades = match_orders(&orders).unwrap();
        assert_eq!(trades.len(), 2);
        assert_eq!(
            (trades[0].bond_amount, trades[0].cash_amount),
            (U256::from(4), U256::from(4 * 9800))
        );
        assert_eq!(
            (trades[1].bond_amount, trades[1].cash_amount),
            (U256::from(3), U256::from(3 * 9900))
        );
    }

    #[test]
    fn an_account_never_trades_with_itself() {
        let orders = [
            order("s1", Side::Sell, 1, 10, 9800),
            order("b1", Side::Buy, 1, 10, 9900),
        ];
        assert!(match_orders(&orders).unwrap().is_empty());
    }

    #[test]
    fn matching_is_deterministic() {
        let orders = [
            order("s1", Side::Sell, 1, 5, 9800),
            order("b1", Side::Buy, 2, 3, 9900),
            order("b2", Side::Buy, 3, 4, 9800),
        ];
        assert_eq!(
            match_orders(&orders).unwrap(),
            match_orders(&orders).unwrap()
        );
    }

    #[test]
    fn trade_ids_differ_for_different_pairs_and_do_not_collide_on_concatenation() {
        assert_ne!(trade_id("s1", "b1"), trade_id("s1", "b2"));
        assert_ne!(trade_id("s1", "b1"), trade_id("b1", "s1"));
        // Without a separator these two would hash the same bytes.
        assert_ne!(trade_id("ab", "c"), trade_id("a", "bc"));
    }

    #[test]
    fn rejects_duplicate_ids_zero_quantities_and_zero_bytes() {
        let dup = [
            order("x", Side::Sell, 1, 1, 1),
            order("x", Side::Buy, 2, 1, 1),
        ];
        assert!(matches!(
            match_orders(&dup),
            Err(ServiceError::InvalidOrder { .. })
        ));
        assert!(match_orders(&[order("x", Side::Sell, 1, 0, 1)]).is_err());
        assert!(match_orders(&[order("x", Side::Sell, 1, 1, 0)]).is_err());
        assert!(match_orders(&[order("a\0b", Side::Sell, 1, 1, 1)]).is_err());
        assert!(match_orders(&[order("", Side::Sell, 1, 1, 1)]).is_err());
        assert!(match_orders(&[order("x", Side::Sell, 0, 1, 1)]).is_err());
    }

    #[test]
    fn parses_the_orders_file_format() {
        let json = r#"[{"id":"s1","side":"sell","account":"0x0101010101010101010101010101010101010101","quantity":10,"price":9850}]"#;
        let orders: Vec<Order> = serde_json::from_str(json).unwrap();
        assert_eq!(orders, vec![order("s1", Side::Sell, 1, 10, 9850)]);
    }
}
