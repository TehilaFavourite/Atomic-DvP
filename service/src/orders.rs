//! Orders and the matching rule.
//!
//! An order's id is a hash of its contents and a nonce. It does not depend on where the
//! order sits in the file or on any name the file gives it, so reordering the file changes
//! nothing, and changing any field of an order makes it a different order.
//!
//! Each order is filled whole, once, by one counter-order. The DvP contract enforces the
//! "once": an order id can back a single instruction, ever. Matching here is a pure function
//! of the set of orders it is given, so the same set always produces the same trades.

use std::collections::HashSet;

use alloy::primitives::{keccak256, Address, B256, U256};
use serde::Deserialize;

use crate::error::ServiceError;

/// Domain separators, so order and trade ids cannot collide with each other or with ids
/// made by anything else.
const ORDER_ID_DOMAIN: &[u8] = b"atomic-dvp/order/v1";
const TRADE_ID_DOMAIN: &[u8] = b"atomic-dvp/trade/v2";

/// Which side of the market an order is on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Side {
    Buy,
    Sell,
}

/// One order as written in the orders file.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OrderInput {
    /// Free-text label for logs. Not part of the order id.
    #[serde(default, rename = "ref")]
    pub label: Option<String>,
    pub side: Side,
    /// The account that will deliver bonds (sell) or pay cash (buy).
    pub account: Address,
    /// Number of bonds. The order is filled whole or not at all.
    pub quantity: u64,
    /// Limit price per bond, in minor units (pence).
    pub price: u64,
    /// 32 random bytes chosen by whoever places the order. Two orders with the same terms
    /// are different orders if, and only if, their nonces differ.
    pub nonce: B256,
}

/// An order with its derived id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Order {
    pub id: B256,
    pub label: String,
    pub side: Side,
    pub account: Address,
    pub quantity: u64,
    pub price: u64,
}

impl From<&OrderInput> for Order {
    fn from(input: &OrderInput) -> Self {
        let id = order_id(
            input.side,
            input.account,
            input.quantity,
            input.price,
            input.nonce,
        );
        let label = input.label.clone().unwrap_or_else(|| format!("{id:.8}"));
        Self {
            id,
            label,
            side: input.side,
            account: input.account,
            quantity: input.quantity,
            price: input.price,
        }
    }
}

/// A matched pair of orders: one settlement instruction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Trade {
    /// Instruction id on the DvP contract.
    pub id: B256,
    pub sell_order: B256,
    pub buy_order: B256,
    pub sell_label: String,
    pub buy_label: String,
    pub seller: Address,
    pub buyer: Address,
    pub bond_amount: U256,
    pub cash_amount: U256,
}

/// The id of an order: `keccak256(domain ‖ side ‖ account ‖ quantity ‖ price ‖ nonce)`.
///
/// Every field has a fixed width (1, 20, 8, 8 and 32 bytes), so two different orders can
/// never produce the same preimage.
pub fn order_id(side: Side, account: Address, quantity: u64, price: u64, nonce: B256) -> B256 {
    let mut preimage = Vec::with_capacity(ORDER_ID_DOMAIN.len() + 1 + 20 + 8 + 8 + 32);
    preimage.extend_from_slice(ORDER_ID_DOMAIN);
    preimage.push(match side {
        Side::Sell => 0,
        Side::Buy => 1,
    });
    preimage.extend_from_slice(account.as_slice());
    preimage.extend_from_slice(&quantity.to_be_bytes());
    preimage.extend_from_slice(&price.to_be_bytes());
    preimage.extend_from_slice(nonce.as_slice());
    keccak256(&preimage)
}

/// The instruction id for a matched pair: `keccak256(domain ‖ sell order id ‖ buy order id)`.
pub fn trade_id(sell_order: B256, buy_order: B256) -> B256 {
    let mut preimage = Vec::with_capacity(TRADE_ID_DOMAIN.len() + 64);
    preimage.extend_from_slice(TRADE_ID_DOMAIN);
    preimage.extend_from_slice(sell_order.as_slice());
    preimage.extend_from_slice(buy_order.as_slice());
    keccak256(&preimage)
}

/// Derives ids and rejects order lists that cannot be treated safely.
pub fn load(inputs: &[OrderInput]) -> Result<Vec<Order>, ServiceError> {
    let orders: Vec<Order> = inputs.iter().map(Order::from).collect();
    let mut seen = HashSet::new();
    for order in &orders {
        let invalid = |reason: &str| ServiceError::InvalidOrder {
            id: order.label.clone(),
            reason: reason.to_string(),
        };
        if order.quantity == 0 {
            return Err(invalid("zero quantity"));
        }
        if order.price == 0 {
            return Err(invalid("zero price"));
        }
        if order.account == Address::ZERO {
            return Err(invalid("zero account"));
        }
        if !seen.insert(order.id) {
            return Err(invalid(
                "same terms and nonce as another order; a repeat order needs a new nonce",
            ));
        }
    }
    Ok(orders)
}

/// Whether `sell` and `buy` can be matched with each other.
fn compatible(sell: &Order, buy: &Order) -> bool {
    sell.side == Side::Sell
        && buy.side == Side::Buy
        && sell.price <= buy.price
        && sell.quantity == buy.quantity
        && sell.account != buy.account
}

/// The trade a sell and a buy order make together, or `None` if they cannot be matched.
/// It executes at the sell order's price.
pub fn pair(sell: &Order, buy: &Order) -> Option<Trade> {
    compatible(sell, buy).then(|| Trade {
        id: trade_id(sell.id, buy.id),
        sell_order: sell.id,
        buy_order: buy.id,
        sell_label: sell.label.clone(),
        buy_label: buy.label.clone(),
        seller: sell.account,
        buyer: buy.account,
        bond_amount: U256::from(sell.quantity),
        // u64 * u64 always fits in U256.
        cash_amount: U256::from(sell.quantity) * U256::from(sell.price),
    })
}

/// Matches buy orders against sell orders.
///
/// Rule: buy orders are taken best price first (highest), sell orders best price first
/// (lowest); ties go to the lower order id. Each buy takes the first sell that is still
/// free, is for the same quantity, is priced at or below the buy's limit and belongs to a
/// different account. Every order is used at most once.
///
/// The result depends only on the set of orders, never on the order they are listed in.
pub fn match_orders(orders: &[Order]) -> Vec<Trade> {
    let mut sells: Vec<&Order> = orders.iter().filter(|o| o.side == Side::Sell).collect();
    let mut buys: Vec<&Order> = orders.iter().filter(|o| o.side == Side::Buy).collect();
    sells.sort_by_key(|o| (o.price, o.id));
    buys.sort_by_key(|o| (std::cmp::Reverse(o.price), o.id));

    let mut taken = vec![false; sells.len()];
    let mut trades = Vec::new();
    for buy in buys {
        let found = sells
            .iter()
            .enumerate()
            .find(|(i, sell)| !taken[*i] && compatible(sell, buy));
        if let Some((i, sell)) = found {
            taken[i] = true;
            if let Some(trade) = pair(sell, buy) {
                trades.push(trade);
            }
        }
    }
    trades
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn addr(n: u8) -> Address {
        Address::repeat_byte(n)
    }

    pub(crate) fn input(
        side: Side,
        account: u8,
        quantity: u64,
        price: u64,
        nonce: u8,
    ) -> OrderInput {
        OrderInput {
            label: None,
            side,
            account: addr(account),
            quantity,
            price,
            nonce: B256::repeat_byte(nonce),
        }
    }

    fn order(side: Side, account: u8, quantity: u64, price: u64, nonce: u8) -> Order {
        Order::from(&input(side, account, quantity, price, nonce))
    }

    #[test]
    fn matches_a_crossing_pair_at_the_sell_price() {
        let (sell, buy) = (
            order(Side::Sell, 1, 10, 9850, 1),
            order(Side::Buy, 2, 10, 9900, 2),
        );
        let trades = match_orders(&[sell.clone(), buy.clone()]);
        assert_eq!(trades.len(), 1);
        assert_eq!(trades[0].seller, addr(1));
        assert_eq!(trades[0].buyer, addr(2));
        assert_eq!(trades[0].bond_amount, U256::from(10));
        assert_eq!(trades[0].cash_amount, U256::from(10 * 9850));
        assert_eq!(trades[0].id, trade_id(sell.id, buy.id));
        assert_eq!(
            (trades[0].sell_order, trades[0].buy_order),
            (sell.id, buy.id)
        );
    }

    #[test]
    fn does_not_match_when_prices_do_not_cross() {
        assert!(match_orders(&[
            order(Side::Sell, 1, 10, 10000, 1),
            order(Side::Buy, 2, 10, 9999, 2)
        ])
        .is_empty());
    }

    #[test]
    fn orders_fill_whole_or_not_at_all() {
        // A buy for 6 does not take part of a sell for 10.
        assert!(match_orders(&[
            order(Side::Sell, 1, 10, 9800, 1),
            order(Side::Buy, 2, 6, 9900, 2)
        ])
        .is_empty());
    }

    #[test]
    fn an_account_never_trades_with_itself() {
        assert!(match_orders(&[
            order(Side::Sell, 1, 10, 9800, 1),
            order(Side::Buy, 1, 10, 9900, 2)
        ])
        .is_empty());
    }

    #[test]
    fn every_order_is_used_at_most_once() {
        // One sell, two buys that both cross it: only one trade.
        let orders = [
            order(Side::Sell, 1, 5, 9800, 1),
            order(Side::Buy, 2, 5, 9900, 2),
            order(Side::Buy, 3, 5, 9850, 3),
        ];
        let trades = match_orders(&orders);
        assert_eq!(trades.len(), 1);
        assert_eq!(trades[0].buyer, addr(2), "the higher bid wins");
    }

    #[test]
    fn best_prices_match_first() {
        let cheap = order(Side::Sell, 1, 5, 9700, 1);
        let dear = order(Side::Sell, 3, 5, 9800, 2);
        let low_bid = order(Side::Buy, 2, 5, 9750, 3);
        let high_bid = order(Side::Buy, 4, 5, 9900, 4);
        let trades = match_orders(&[
            dear.clone(),
            low_bid.clone(),
            cheap.clone(),
            high_bid.clone(),
        ]);
        // The high bid goes first and takes the cheapest sell; the low bid cannot afford the other.
        assert_eq!(trades.len(), 1);
        assert_eq!(
            (trades[0].sell_order, trades[0].buy_order),
            (cheap.id, high_bid.id)
        );
    }

    #[test]
    fn matching_does_not_depend_on_file_order() {
        let orders = vec![
            order(Side::Sell, 1, 5, 9800, 1),
            order(Side::Sell, 3, 5, 9800, 2),
            order(Side::Buy, 2, 5, 9900, 3),
            order(Side::Buy, 4, 5, 9900, 4),
            order(Side::Buy, 5, 7, 9900, 5),
            order(Side::Sell, 6, 7, 9900, 6),
        ];
        let mut expected = match_orders(&orders);
        expected.sort_by_key(|t| t.id);
        assert_eq!(expected.len(), 3);

        // Every rotation and the reverse of every rotation.
        for shift in 0..orders.len() {
            let mut rotated = orders.clone();
            rotated.rotate_left(shift);
            for reversed in [false, true] {
                if reversed {
                    rotated.reverse();
                }
                let mut got = match_orders(&rotated);
                got.sort_by_key(|t| t.id);
                assert_eq!(got, expected);
            }
        }
    }

    #[test]
    fn the_order_id_commits_to_every_field_and_the_nonce() {
        let base = order(Side::Sell, 1, 10, 9850, 7).id;
        assert_eq!(
            base,
            order(Side::Sell, 1, 10, 9850, 7).id,
            "same contents, same id"
        );
        assert_ne!(base, order(Side::Buy, 1, 10, 9850, 7).id);
        assert_ne!(base, order(Side::Sell, 2, 10, 9850, 7).id);
        assert_ne!(base, order(Side::Sell, 1, 11, 9850, 7).id);
        assert_ne!(base, order(Side::Sell, 1, 10, 9851, 7).id);
        assert_ne!(base, order(Side::Sell, 1, 10, 9850, 8).id);
    }

    #[test]
    fn the_label_is_not_part_of_the_order_id() {
        let mut named = input(Side::Sell, 1, 10, 9850, 7);
        named.label = Some("desk-A".into());
        assert_eq!(Order::from(&named).id, order(Side::Sell, 1, 10, 9850, 7).id);
    }

    #[test]
    fn the_order_id_matches_a_known_vector() {
        // keccak256("atomic-dvp/order/v1" ‖ 00 ‖ 01×20 ‖ u64(10) ‖ u64(9850) ‖ 07×32), computed
        // independently with `cast keccak`. Guards against an accidental change to the id
        // scheme, which would make every order already used on-chain look new.
        let id = order_id(Side::Sell, addr(1), 10, 9850, B256::repeat_byte(7));
        let expected: B256 = "0x41176349a16f0ea1d68dd8c35e611111df0ac785bf5093adf7b270b92479c938"
            .parse()
            .unwrap();
        assert_eq!(id, expected);
    }

    #[test]
    fn trade_ids_depend_on_both_orders_and_their_roles() {
        let (a, b, c) = (
            B256::repeat_byte(1),
            B256::repeat_byte(2),
            B256::repeat_byte(3),
        );
        assert_ne!(trade_id(a, b), trade_id(a, c));
        assert_ne!(trade_id(a, b), trade_id(b, a));
    }

    #[test]
    fn rejects_duplicates_and_zero_fields() {
        let dup = [input(Side::Sell, 1, 1, 1, 1), input(Side::Sell, 1, 1, 1, 1)];
        assert!(matches!(load(&dup), Err(ServiceError::InvalidOrder { .. })));
        assert!(load(&[input(Side::Sell, 1, 0, 1, 1)]).is_err());
        assert!(load(&[input(Side::Sell, 1, 1, 0, 1)]).is_err());
        assert!(load(&[input(Side::Sell, 0, 1, 1, 1)]).is_err());
        // The same terms with a fresh nonce are a second, separate order.
        assert_eq!(
            load(&[input(Side::Sell, 1, 1, 1, 1), input(Side::Sell, 1, 1, 1, 2)])
                .unwrap()
                .len(),
            2
        );
    }

    #[test]
    fn parses_the_orders_file_format() {
        let json = r#"[{"ref":"s1","side":"sell","account":"0x0101010101010101010101010101010101010101",
            "quantity":10,"price":9850,
            "nonce":"0x0707070707070707070707070707070707070707070707070707070707070707"}]"#;
        let inputs: Vec<OrderInput> = serde_json::from_str(json).unwrap();
        let orders = load(&inputs).unwrap();
        assert_eq!(orders[0].id, order(Side::Sell, 1, 10, 9850, 7).id);
        assert_eq!(orders[0].label, "s1");
        // An order without a nonce, or with a field the service does not know, is refused.
        assert!(serde_json::from_str::<Vec<OrderInput>>(r#"[{"side":"sell","account":"0x0101010101010101010101010101010101010101","quantity":1,"price":1}]"#).is_err());
        assert!(serde_json::from_str::<Vec<OrderInput>>(r#"[{"id":"s1","side":"sell","account":"0x0101010101010101010101010101010101010101","quantity":1,"price":1,"nonce":"0x0707070707070707070707070707070707070707070707070707070707070707"}]"#).is_err());
    }
}
