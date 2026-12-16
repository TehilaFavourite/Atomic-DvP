// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AgentRole} from "../access/AgentRole.sol";

/// @title Tokenised bank deposit
/// @notice Cash leg of the settlement: an ERC-20 claim on a bank, held and moved only by the
///         bank's approved customers. Issuers (the bank's operational keys) approve accounts
///         and mint and burn against real deposits and withdrawals.
/// @dev Issuers are the agents of `AgentRole`; the owner (governance) appoints and dismisses
///      them. Two decimals: one token unit is one minor currency unit (a penny).
contract TokenisedDeposit is AgentRole {
    /// @notice Token name.
    string public name;

    /// @notice Token symbol.
    string public symbol;

    /// @notice Amounts are in minor units (pence).
    uint8 public constant decimals = 2;

    /// @notice Total deposits tokenised.
    uint256 public totalSupply;

    /// @notice Balance of each account.
    mapping(address account => uint256) public balanceOf;

    /// @notice Amount `spender` may move from `holder`.
    mapping(address holder => mapping(address spender => uint256)) public allowance;

    /// @notice Accounts approved to hold and move the deposit token.
    mapping(address account => bool) public isAllowed;

    /// @notice ERC-20 transfer event; `from` is zero for a mint and `to` is zero for a burn.
    event Transfer(address indexed from, address indexed to, uint256 value);

    /// @notice ERC-20 approval event.
    event Approval(address indexed owner, address indexed spender, uint256 value);

    /// @notice Emitted when `account` is approved or removed by `issuer`.
    event AllowedSet(address indexed account, bool allowed, address indexed issuer);

    /// @notice The zero address cannot be approved.
    error ZeroAddress();

    /// @notice `account` is not an approved account.
    error NotAllowed(address account);

    /// @notice `account` holds less than `needed`.
    error InsufficientBalance(address account, uint256 balance, uint256 needed);

    /// @notice `spender` is approved for less than `needed`.
    error InsufficientAllowance(address spender, uint256 allowance, uint256 needed);

    /// @param initialOwner Governance account that appoints and dismisses issuers.
    /// @param name_ Token name.
    /// @param symbol_ Token symbol.
    constructor(address initialOwner, string memory name_, string memory symbol_) AgentRole(initialOwner) {
        name = name_;
        symbol = symbol_;
    }

    // -------------------------------------------------------------------------------------
    // Issuer actions
    // -------------------------------------------------------------------------------------

    /// @notice Approves or removes `account`. A removed account keeps its balance but can
    ///         neither send nor receive until approved again; an issuer can still burn it.
    /// @param account Customer account.
    /// @param allowed True to approve.
    function setAllowed(address account, bool allowed) external onlyAgent {
        if (account == address(0)) revert ZeroAddress();
        isAllowed[account] = allowed;
        emit AllowedSet(account, allowed, msg.sender);
    }

    /// @notice Credits `value` to an approved account, against a real deposit.
    /// @param to Approved account.
    /// @param value Amount in minor units.
    function mint(address to, uint256 value) external onlyAgent {
        if (!isAllowed[to]) revert NotAllowed(to);
        totalSupply += value;
        // Cannot overflow: balanceOf[to] <= totalSupply, which was just checked not to overflow.
        unchecked {
            balanceOf[to] += value;
        }
        emit Transfer(address(0), to, value);
    }

    /// @notice Removes `value` from `from`, against a withdrawal or to correct an error.
    ///         Works whether or not `from` is still approved.
    /// @param from Account to debit.
    /// @param value Amount in minor units.
    function burn(address from, uint256 value) external onlyAgent {
        uint256 balance = balanceOf[from];
        if (balance < value) revert InsufficientBalance(from, balance, value);
        // Cannot underflow: balance >= value was checked above, and totalSupply >= balance.
        unchecked {
            balanceOf[from] = balance - value;
            totalSupply -= value;
        }
        emit Transfer(from, address(0), value);
    }

    // -------------------------------------------------------------------------------------
    // Customer transfers
    // -------------------------------------------------------------------------------------

    /// @notice Sets how much `spender` may move from the caller's balance.
    /// @param spender Account allowed to call `transferFrom`.
    /// @param value New allowance.
    /// @return Always true.
    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @notice Moves `value` from the caller to `to`. Both must be approved accounts.
    /// @param to Receiver.
    /// @param value Amount in minor units.
    /// @return Always true; failures revert.
    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @notice Moves `value` from `from` to `to` using the caller's allowance. `from` and `to`
    ///         must be approved accounts; the caller need not be, because it never holds the
    ///         cash. The DvP contract settles the cash leg through this.
    /// @dev An allowance of `type(uint256).max` is not reduced.
    /// @param from Payer.
    /// @param to Receiver.
    /// @param value Amount in minor units.
    /// @return Always true; failures revert.
    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < value) revert InsufficientAllowance(msg.sender, allowed, value);
            // Cannot underflow: allowed >= value was checked on the line above.
            unchecked {
                allowance[from][msg.sender] = allowed - value;
            }
        }
        _transfer(from, to, value);
        return true;
    }

    /// @dev Unlike the bond, both sides are checked: the token is a liability of the bank to
    ///      its own customers, so a removed account can neither pay nor be paid. `to` cannot
    ///      be zero because zero can never be approved.
    function _transfer(address from, address to, uint256 value) private {
        if (!isAllowed[from]) revert NotAllowed(from);
        if (!isAllowed[to]) revert NotAllowed(to);
        uint256 balance = balanceOf[from];
        if (balance < value) revert InsufficientBalance(from, balance, value);
        // Cannot underflow: balance >= value. Cannot overflow: the sum of all balances equals
        // totalSupply, which fits in uint256.
        unchecked {
            balanceOf[from] = balance - value;
            balanceOf[to] += value;
        }
        emit Transfer(from, to, value);
    }
}
