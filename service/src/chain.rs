//! The real [`Ledger`]: the DvP contract on the Besu network, through `alloy`.

use std::path::Path;

use alloy::contract::Error as ContractError;
use alloy::network::EthereumWallet;
use alloy::primitives::{Address, B256};
use alloy::providers::{DynProvider, PendingTransactionError, Provider, ProviderBuilder};
use alloy::rpc::types::BlockNumberOrTag;
use alloy::signers::local::PrivateKeySigner;
use alloy::transports::{RpcError, TransportErrorKind};

use crate::error::ServiceError;
use crate::orders::Trade;
use crate::reconcile::{InstructionState, Ledger, Terms};
use crate::retry::{with_backoff, Backoff};

/// Generated bindings for the DvP contract.
mod bindings {
    // `propose` takes eight arguments on-chain, so the generated Rust method does too.
    #![allow(clippy::too_many_arguments)]
    use alloy::sol;

    sol! {
        #[sol(rpc)]
        #[derive(Debug)]
        contract DvP {
            enum State { None, Proposed, Affirmed, Settled, Cancelled, Expired }

            struct Instruction {
                address seller;
                uint64 expiry;
                State state;
                bool sellerAffirmed;
                bool buyerAffirmed;
                address buyer;
                uint256 bondAmount;
                uint256 cashAmount;
            }

            error InvalidParties();
            error ZeroAmount();
            error ExpiryNotInFuture(uint64 expiry);
            error InstructionExists(bytes32 id);
            error ZeroOrderId();
            error OrderAlreadyUsed(bytes32 orderId, bytes32 instructionId);
            error WrongState(bytes32 id, State current);
            error InstructionPastExpiry(bytes32 id, uint64 expiry);
            error NotPartyOrOperator(address caller);
            error BondLegFailed(bytes32 id, bytes reason);
            error CashLegFailed(bytes32 id, bytes reason);

            function propose(bytes32 id, bytes32 sellOrderId, bytes32 buyOrderId, address seller, address buyer, uint256 bondAmount, uint256 cashAmount, uint64 expiry) external;
            function settle(bytes32 id) external;
            function getInstruction(bytes32 id) external view returns (Instruction memory);
            function stateOf(bytes32 id) external view returns (State);
            function instructionOfOrder(bytes32 orderId) external view returns (bytes32);
            function isAgent(address account) external view returns (bool);
        }
    }
}
use bindings::DvP;

/// Gas price for every transaction. The network is a free-gas chain (see docs/decisions.md);
/// setting it also makes `alloy` build legacy transactions, as the deployment scripts do.
const GAS_PRICE: u128 = 0;

/// A connection to the DvP contract that signs as the operator.
pub struct DvpClient {
    dvp: DvP::DvPInstance<DynProvider>,
    operator: Address,
}

fn transport(err: RpcError<TransportErrorKind>) -> ServiceError {
    match err {
        // The node answered with a JSON-RPC error: a considered rejection, not an outage.
        RpcError::ErrorResp(payload) => ServiceError::Rejected(payload.to_string()),
        other => ServiceError::Transport(other.to_string()),
    }
}

fn contract(err: ContractError) -> ServiceError {
    if let Some(decoded) = err.as_decoded_interface_error::<DvP::DvPErrors>() {
        return ServiceError::Rejected(format!("{decoded:?}"));
    }
    match err {
        ContractError::TransportError(inner) => transport(inner),
        other => ServiceError::Rejected(other.to_string()),
    }
}

fn pending(err: PendingTransactionError) -> ServiceError {
    match err {
        PendingTransactionError::TransportError(inner) => transport(inner),
        // Dropped subscriptions and receipt timeouts: the transaction may still be mined.
        // Reported as transport so the caller re-reads state rather than assuming failure.
        other => ServiceError::Transport(other.to_string()),
    }
}

impl DvpClient {
    /// Connects, checks the chain id, and checks that `dvp` has code.
    pub async fn connect(
        rpc_url: &str,
        chain_id: u64,
        dvp: Address,
        keystore: &Path,
        password: &str,
    ) -> Result<Self, ServiceError> {
        let signer = PrivateKeySigner::decrypt_keystore(keystore, password)
            .map_err(|e| ServiceError::Keystore(e.to_string()))?;
        let operator = signer.address();
        let url = rpc_url
            .parse()
            .map_err(|_| ServiceError::InvalidRpcUrl(rpc_url.to_string()))?;
        let provider = ProviderBuilder::new()
            .wallet(EthereumWallet::from(signer))
            .connect_http(url)
            .erased();

        let backoff = Backoff::default();
        let actual = with_backoff("read chain id", backoff, || async {
            provider.get_chain_id().await.map_err(transport)
        })
        .await?;
        if actual != chain_id {
            return Err(ServiceError::WrongChain {
                expected: chain_id,
                actual,
            });
        }
        let code = with_backoff("read contract code", backoff, || async {
            provider.get_code_at(dvp).await.map_err(transport)
        })
        .await?;
        if code.is_empty() {
            return Err(ServiceError::Rejected(format!(
                "no contract code at DvP address {dvp}"
            )));
        }
        Ok(Self {
            dvp: DvP::new(dvp, provider),
            operator,
        })
    }

    /// The account the service signs with.
    pub fn operator(&self) -> Address {
        self.operator
    }

    /// Whether the operator account holds the operator (agent) role on the DvP contract.
    pub async fn operator_is_agent(&self) -> Result<bool, ServiceError> {
        self.dvp
            .isAgent(self.operator)
            .call()
            .await
            .map_err(contract)
    }
}

impl Ledger for DvpClient {
    async fn state(&self, id: B256) -> Result<InstructionState, ServiceError> {
        let state = self.dvp.stateOf(id).call().await.map_err(contract)?;
        InstructionState::from_u8(state as u8)
    }

    async fn terms(&self, id: B256) -> Result<Terms, ServiceError> {
        let ins = self.dvp.getInstruction(id).call().await.map_err(contract)?;
        Ok(Terms {
            seller: ins.seller,
            buyer: ins.buyer,
            bond_amount: ins.bondAmount,
            cash_amount: ins.cashAmount,
        })
    }

    async fn order_instruction(&self, order: B256) -> Result<Option<B256>, ServiceError> {
        let instruction = self
            .dvp
            .instructionOfOrder(order)
            .call()
            .await
            .map_err(contract)?;
        Ok((!instruction.is_zero()).then_some(instruction))
    }

    async fn now(&self) -> Result<u64, ServiceError> {
        let block = self
            .dvp
            .provider()
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await
            .map_err(transport)?
            .ok_or_else(|| ServiceError::Rejected("node returned no latest block".into()))?;
        Ok(block.header.timestamp)
    }

    async fn propose(&self, trade: &Trade, expiry: u64) -> Result<(), ServiceError> {
        let call = self
            .dvp
            .propose(
                trade.id,
                trade.sell_order,
                trade.buy_order,
                trade.seller,
                trade.buyer,
                trade.bond_amount,
                trade.cash_amount,
                expiry,
            )
            .gas_price(GAS_PRICE);
        // `send` estimates gas first, so a call that would revert is rejected here with the
        // contract's own error and never reaches a block.
        let receipt = call
            .send()
            .await
            .map_err(contract)?
            .get_receipt()
            .await
            .map_err(pending)?;
        if !receipt.status() {
            return Err(ServiceError::Reverted(receipt.transaction_hash));
        }
        println!(
            "info  {} proposed in tx {}",
            trade.id, receipt.transaction_hash
        );
        Ok(())
    }

    async fn settle(&self, id: B256) -> Result<(), ServiceError> {
        let receipt = self
            .dvp
            .settle(id)
            .gas_price(GAS_PRICE)
            .send()
            .await
            .map_err(contract)?
            .get_receipt()
            .await
            .map_err(pending)?;
        if !receipt.status() {
            return Err(ServiceError::Reverted(receipt.transaction_hash));
        }
        println!("info  {id} settled in tx {}", receipt.transaction_hash);
        Ok(())
    }
}
