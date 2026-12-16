//! Settlement service: match orders, propose the trades as DvP instructions, and settle each
//! one once both parties have affirmed it.
//!
//! The service holds one key, the operator's. It cannot affirm for a party and cannot move
//! anyone's tokens except through an instruction both parties have affirmed on-chain.

mod chain;
mod error;
mod orders;
mod reconcile;
mod retry;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

use alloy::primitives::Address;
use clap::Parser;
use serde::Deserialize;

use crate::chain::DvpClient;
use crate::error::ServiceError;
use crate::orders::{OrderInput, Trade};
use crate::reconcile::{InstructionState, Settings};
use crate::retry::Backoff;

/// Command-line options.
#[derive(Debug, Parser)]
#[command(about = "Matches bond orders and drives DvP instructions to settlement")]
struct Args {
    /// Deployment record written by the deploy scripts.
    #[arg(long, default_value = "deployments/local.json")]
    deployments: PathBuf,
    /// Orders to match (JSON array).
    #[arg(long)]
    orders: PathBuf,
    /// Encrypted keystore of the operator account.
    #[arg(long, default_value = "network/keys/operator")]
    keystore: PathBuf,
    /// File holding the keystore password.
    #[arg(long, default_value = "network/keys/.password")]
    password_file: PathBuf,
    /// Overrides the RPC URL from the deployment record.
    #[arg(long)]
    rpc_url: Option<String>,
    /// Seconds a newly proposed instruction stays valid.
    #[arg(long, default_value_t = 600)]
    ttl_secs: u64,
    /// Seconds between passes over the trades.
    #[arg(long, default_value_t = 2)]
    poll_secs: u64,
    /// Stop after this many seconds even if some trades are still waiting for the parties.
    /// Without it the service runs until every trade is settled, cancelled or expired.
    #[arg(long)]
    max_wait_secs: Option<u64>,
    /// Print the matched trades and exit without contacting the chain.
    #[arg(long)]
    dry_run: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Deployments {
    chain_id: u64,
    rpc_url: String,
    contracts: Option<Contracts>,
}

#[derive(Debug, Deserialize)]
struct Contracts {
    dvp: Option<Address>,
}

fn read(path: &Path) -> Result<String, ServiceError> {
    std::fs::read_to_string(path).map_err(|source| ServiceError::ReadFile {
        path: path.display().to_string(),
        source,
    })
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T, ServiceError> {
    serde_json::from_str(&read(path)?).map_err(|source| ServiceError::ParseFile {
        path: path.display().to_string(),
        source,
    })
}

fn print_trades(trades: &[Trade]) {
    println!("info  {} trades", trades.len());
    for t in trades {
        println!(
            "info  trade {} sell={} buy={} bonds={} cash={}",
            t.id, t.sell_label, t.buy_label, t.bond_amount, t.cash_amount
        );
    }
}

async fn run(args: Args) -> Result<bool, ServiceError> {
    let inputs: Vec<OrderInput> = read_json(&args.orders)?;
    let orders = orders::load(&inputs)?;
    for o in &orders {
        println!(
            "info  order {} ref={} {:?} qty={} price={}",
            o.id, o.label, o.side, o.quantity, o.price
        );
    }
    if args.dry_run {
        // Without the chain every order is treated as unused.
        print_trades(&orders::match_orders(&orders));
        return Ok(true);
    }

    let deployments: Deployments = read_json(&args.deployments)?;
    let dvp = deployments
        .contracts
        .and_then(|c| c.dvp)
        .ok_or(ServiceError::MissingDeployment("contracts.dvp"))?;
    let rpc_url = args.rpc_url.unwrap_or(deployments.rpc_url);
    let password = read(&args.password_file)?;
    let client = DvpClient::connect(
        &rpc_url,
        deployments.chain_id,
        dvp,
        &args.keystore,
        password.trim_end_matches(['\r', '\n']),
    )
    .await?;
    println!(
        "info  operator {} on chain {} dvp {}",
        client.operator(),
        deployments.chain_id,
        dvp
    );
    if !client.operator_is_agent().await? {
        return Err(ServiceError::Rejected(format!(
            "{} is not an operator on the DvP contract",
            client.operator()
        )));
    }

    let settings = Settings {
        ttl_secs: args.ttl_secs,
        poll: Duration::from_secs(args.poll_secs.max(1)),
        max_wait: args.max_wait_secs.map(Duration::from_secs),
        backoff: Backoff::default(),
    };
    // Which orders are already used is read from the contract, not remembered or assumed.
    let trades = reconcile::plan(&client, &orders, settings.backoff).await?;
    print_trades(&trades);
    let outcomes = reconcile::run(&client, &trades, settings).await?;

    let mut all_done = true;
    for o in &outcomes {
        println!(
            "result {} {:?} proposedNow={} settledNow={} orderSpent={}",
            o.id, o.state, o.proposed_now, o.settled_now, o.order_spent
        );
        all_done &= o.is_done();
    }
    let settled = outcomes
        .iter()
        .filter(|o| o.state == InstructionState::Settled)
        .count();
    println!("info  {settled} of {} trades settled", outcomes.len());
    Ok(all_done)
}

#[tokio::main]
async fn main() -> ExitCode {
    match run(Args::parse()).await {
        Ok(true) => ExitCode::SUCCESS,
        // Stopped at --max-wait-secs with trades still waiting on the parties.
        Ok(false) => ExitCode::from(2),
        Err(err) => {
            eprintln!("error {err}");
            ExitCode::FAILURE
        }
    }
}
