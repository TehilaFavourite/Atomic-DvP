// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AgentRole} from "../access/AgentRole.sol";

/// @dev The one token function settlement needs. Both project tokens revert on failure and
///      return true on success.
interface ITransferFrom {
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

/// @title Delivery-versus-payment settlement
/// @notice Settles a bond sale atomically: bonds move seller to buyer and cash moves buyer to
///         seller in one transaction, or neither moves.
/// @dev No escrow. Each party approves this contract on the token it delivers, and `settle`
///      pulls both legs with `transferFrom`. The contract never holds assets, so there is
///      nothing to refund when an instruction is cancelled or expires. Every token-level
///      rule (identity, compliance, freeze, allowlist, balance) is checked by the tokens at
///      settlement time. Operators are the agents of `AgentRole`; they can only propose.
contract DvP is AgentRole {
    /// @notice Lifecycle of an instruction. `None` means the id has never been used.
    ///         `Settled`, `Cancelled` and `Expired` are final.
    enum State {
        None,
        Proposed,
        Affirmed,
        Settled,
        Cancelled,
        Expired
    }

    /// @notice One settlement instruction.
    /// @dev Packed into four slots: (seller, expiry, state, flags), buyer, and the amounts.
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

    /// @notice Bond token: delivered by the seller.
    ITransferFrom public immutable bond;

    /// @notice Cash token: paid by the buyer.
    ITransferFrom public immutable cash;

    mapping(bytes32 id => Instruction) private _instructions;

    /// @notice The instruction an order was used for, or zero if the order has never been
    ///         used. An order backs at most one instruction, ever: the entry is not cleared
    ///         when that instruction is cancelled or expires.
    mapping(bytes32 orderId => bytes32 instructionId) public instructionOfOrder;

    /// @notice Emitted when an instruction is created.
    event InstructionProposed(
        bytes32 indexed id,
        address indexed seller,
        address indexed buyer,
        uint256 bondAmount,
        uint256 cashAmount,
        uint64 expiry,
        address proposer
    );

    /// @notice Emitted with `InstructionProposed`: the two orders the instruction consumes.
    event OrdersConsumed(bytes32 indexed id, bytes32 indexed sellOrderId, bytes32 indexed buyOrderId);

    /// @notice Emitted when `party` affirms. `fullyAffirmed` is true once both have.
    event InstructionAffirmed(bytes32 indexed id, address indexed party, bool fullyAffirmed);

    /// @notice Emitted when both legs have moved.
    event InstructionSettled(bytes32 indexed id, address indexed submitter);

    /// @notice Emitted when `party` cancels.
    event InstructionCancelled(bytes32 indexed id, address indexed party);

    /// @notice Emitted when an instruction past its expiry is marked expired.
    event InstructionExpired(bytes32 indexed id);

    /// @notice A required address was zero.
    error ZeroAddress();

    /// @notice Seller and buyer must be two different, non-zero accounts.
    error InvalidParties();

    /// @notice Both legs must be non-zero.
    error ZeroAmount();

    /// @notice The expiry must be in the future.
    error ExpiryNotInFuture(uint64 expiry);

    /// @notice An instruction with this id already exists (in any state).
    error InstructionExists(bytes32 id);

    /// @notice An order id was zero.
    error ZeroOrderId();

    /// @notice The order already backs instruction `instructionId` and cannot back another.
    error OrderAlreadyUsed(bytes32 orderId, bytes32 instructionId);

    /// @notice The instruction is not in a state that allows this action.
    error WrongState(bytes32 id, State current);

    /// @notice The instruction's expiry has passed.
    error InstructionPastExpiry(bytes32 id, uint64 expiry);

    /// @notice The instruction's expiry has not passed yet.
    error NotYetExpired(bytes32 id, uint64 expiry);

    /// @notice The caller is neither the seller nor the buyer.
    error NotParty(bytes32 id, address caller);

    /// @notice The caller is neither a party to the instruction nor an operator.
    error NotPartyOrOperator(address caller);

    /// @notice The caller has already affirmed.
    error AlreadyAffirmed(bytes32 id, address party);

    /// @notice The bond leg failed; `reason` is the bond token's revert data.
    error BondLegFailed(bytes32 id, bytes reason);

    /// @notice The cash leg failed; `reason` is the cash token's revert data.
    error CashLegFailed(bytes32 id, bytes reason);

    /// @param initialOwner Governance account that appoints and dismisses operators.
    /// @param bond_ Bond token.
    /// @param cash_ Cash token.
    constructor(address initialOwner, ITransferFrom bond_, ITransferFrom cash_) AgentRole(initialOwner) {
        if (address(bond_) == address(0) || address(cash_) == address(0)) revert ZeroAddress();
        bond = bond_;
        cash = cash_;
    }

    /// @notice Creates an instruction for `seller` to deliver `bondAmount` bonds to `buyer`
    ///         against `cashAmount` of cash. Callable by an operator or by either party.
    ///         Proposing does not affirm: each party must call `affirm` itself.
    /// @dev The id is chosen by the caller and can never be reused, in any state. The
    ///      settlement service derives it from the matched orders, so a retry or restart
    ///      that proposes the same trade again reverts instead of creating a duplicate.
    ///      Each order id is also single-use, independently of the instruction id: an order
    ///      that has backed one instruction can never back another, whatever became of the
    ///      first. That holds even if the service re-matches the order with a different
    ///      counterparty, which would produce a different instruction id. An order that was
    ///      proposed and then cancelled or expired is spent; the party places a new order.
    ///      The contract does not check what an order id commits to. It is an opaque
    ///      reference; the parties' own `affirm` calls are their consent to the terms.
    /// @param id Unique reference for this trade.
    /// @param sellOrderId The seller's order this instruction fills. Single-use, non-zero.
    /// @param buyOrderId The buyer's order this instruction fills. Single-use, non-zero.
    /// @param seller Account delivering bonds.
    /// @param buyer Account paying cash.
    /// @param bondAmount Number of bonds.
    /// @param cashAmount Cash in minor units.
    /// @param expiry Unix time from which the instruction can no longer be affirmed or settled.
    function propose(
        bytes32 id,
        bytes32 sellOrderId,
        bytes32 buyOrderId,
        address seller,
        address buyer,
        uint256 bondAmount,
        uint256 cashAmount,
        uint64 expiry
    ) external {
        if (msg.sender != seller && msg.sender != buyer && !isAgent[msg.sender]) {
            revert NotPartyOrOperator(msg.sender);
        }
        if (seller == address(0) || buyer == address(0) || seller == buyer) revert InvalidParties();
        if (bondAmount == 0 || cashAmount == 0) revert ZeroAmount();
        if (expiry <= block.timestamp) revert ExpiryNotInFuture(expiry);
        Instruction storage ins = _instructions[id];
        if (ins.state != State.None) revert InstructionExists(id);
        _consumeOrder(sellOrderId, id);
        // A sell order and a buy order with the same id fail here: the id was just consumed.
        _consumeOrder(buyOrderId, id);

        ins.seller = seller;
        ins.buyer = buyer;
        ins.bondAmount = bondAmount;
        ins.cashAmount = cashAmount;
        ins.expiry = expiry;
        ins.state = State.Proposed;

        emit InstructionProposed(id, seller, buyer, bondAmount, cashAmount, expiry, msg.sender);
        emit OrdersConsumed(id, sellOrderId, buyOrderId);
    }

    /// @dev Marks `orderId` as used by instruction `id`, or reverts if it is zero or was
    ///      already used.
    function _consumeOrder(bytes32 orderId, bytes32 id) private {
        if (orderId == bytes32(0)) revert ZeroOrderId();
        bytes32 usedBy = instructionOfOrder[orderId];
        if (usedBy != bytes32(0)) revert OrderAlreadyUsed(orderId, usedBy);
        instructionOfOrder[orderId] = id;
    }

    /// @notice Records the caller's agreement to the instruction's terms. When both parties
    ///         have affirmed, the instruction becomes `Affirmed` and can be settled.
    /// @param id Instruction id.
    function affirm(bytes32 id) external {
        Instruction storage ins = _instructions[id];
        if (ins.state != State.Proposed) revert WrongState(id, ins.state);
        if (block.timestamp >= ins.expiry) revert InstructionPastExpiry(id, ins.expiry);

        if (msg.sender == ins.seller) {
            if (ins.sellerAffirmed) revert AlreadyAffirmed(id, msg.sender);
            ins.sellerAffirmed = true;
        } else if (msg.sender == ins.buyer) {
            if (ins.buyerAffirmed) revert AlreadyAffirmed(id, msg.sender);
            ins.buyerAffirmed = true;
        } else {
            revert NotParty(id, msg.sender);
        }

        bool both = ins.sellerAffirmed && ins.buyerAffirmed;
        if (both) ins.state = State.Affirmed;
        emit InstructionAffirmed(id, msg.sender, both);
    }

    /// @notice Moves both legs of an affirmed, unexpired instruction. Anyone may call it: both
    ///         parties have already agreed, and the caller can change nothing about the trade.
    /// @dev The state is set to `Settled` before the token calls, so a second call (or a
    ///      re-entrant one) fails with `WrongState`. If either leg fails the whole
    ///      transaction reverts: the first leg is undone, the state returns to `Affirmed`,
    ///      and settlement can be tried again until expiry.
    /// @param id Instruction id.
    function settle(bytes32 id) external {
        Instruction storage ins = _instructions[id];
        if (ins.state != State.Affirmed) revert WrongState(id, ins.state);
        if (block.timestamp >= ins.expiry) revert InstructionPastExpiry(id, ins.expiry);

        ins.state = State.Settled;
        address seller = ins.seller;
        address buyer = ins.buyer;

        try bond.transferFrom(seller, buyer, ins.bondAmount) returns (bool ok) {
            if (!ok) revert BondLegFailed(id, "");
        } catch (bytes memory reason) {
            revert BondLegFailed(id, reason);
        }
        try cash.transferFrom(buyer, seller, ins.cashAmount) returns (bool ok) {
            if (!ok) revert CashLegFailed(id, "");
        } catch (bytes memory reason) {
            revert CashLegFailed(id, reason);
        }

        emit InstructionSettled(id, msg.sender);
    }

    /// @notice Withdraws from an instruction that has not settled. Either party may cancel,
    ///         before or after affirming, without the other's consent.
    /// @dev Unilateral on purpose: with no escrow a party could always block settlement by
    ///      removing its allowance, so requiring both to agree would add nothing. Cancelling
    ///      is allowed after expiry too; the instruction is dead either way.
    /// @param id Instruction id.
    function cancel(bytes32 id) external {
        Instruction storage ins = _instructions[id];
        if (ins.state != State.Proposed && ins.state != State.Affirmed) revert WrongState(id, ins.state);
        if (msg.sender != ins.seller && msg.sender != ins.buyer) revert NotParty(id, msg.sender);
        ins.state = State.Cancelled;
        emit InstructionCancelled(id, msg.sender);
    }

    /// @notice Marks an instruction past its expiry as `Expired`. Anyone may call it. This is
    ///         bookkeeping: `affirm` and `settle` already refuse an instruction past expiry.
    /// @param id Instruction id.
    function expire(bytes32 id) external {
        Instruction storage ins = _instructions[id];
        if (ins.state != State.Proposed && ins.state != State.Affirmed) revert WrongState(id, ins.state);
        if (block.timestamp < ins.expiry) revert NotYetExpired(id, ins.expiry);
        ins.state = State.Expired;
        emit InstructionExpired(id);
    }

    /// @notice Returns the stored instruction. Its `state` is the stored one; use `stateOf`
    ///         for the state that accounts for time.
    /// @param id Instruction id.
    /// @return The instruction; all zero if the id has never been used.
    function getInstruction(bytes32 id) external view returns (Instruction memory) {
        return _instructions[id];
    }

    /// @notice Effective state of an instruction: a `Proposed` or `Affirmed` instruction past
    ///         its expiry reports `Expired` even if nobody has called `expire`.
    /// @param id Instruction id.
    /// @return The effective state.
    function stateOf(bytes32 id) external view returns (State) {
        Instruction storage ins = _instructions[id];
        State s = ins.state;
        if ((s == State.Proposed || s == State.Affirmed) && block.timestamp >= ins.expiry) {
            return State.Expired;
        }
        return s;
    }
}
