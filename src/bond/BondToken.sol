// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AgentRole} from "../access/AgentRole.sol";
import {IdentityRegistry} from "./IdentityRegistry.sol";
import {Compliance} from "./Compliance.sol";

/// @title Tokenised bond (ERC-3643 style)
/// @notice An ERC-20 whose transfers succeed only when the receiver is a verified investor and
///         the offering's compliance rules allow it. Agents can pause, freeze wallets, mint,
///         burn and force a transfer.
/// @dev Written from scratch to show the core of ERC-3643; docs/decisions.md lists what the
///      reference implementation has that this does not. One token is one whole bond
///      (`decimals` is 0).
contract BondToken is AgentRole {
    /// @notice Token name.
    string public name;

    /// @notice Token symbol.
    string public symbol;

    /// @notice One token is one whole bond.
    uint8 public constant decimals = 0;

    /// @notice Total bonds in issue.
    uint256 public totalSupply;

    /// @notice Bond balance of each wallet.
    mapping(address account => uint256) public balanceOf;

    /// @notice Amount `spender` may move from `holder`.
    mapping(address holder => mapping(address spender => uint256)) public allowance;

    /// @notice Registry asked whether a receiver is a verified investor.
    IdentityRegistry public identityRegistry;

    /// @notice Offering rules asked on every transfer and mint.
    Compliance public compliance;

    /// @notice While true, investor transfers are blocked.
    bool public paused;

    /// @notice Wallets blocked from sending and receiving.
    mapping(address wallet => bool) public isFrozen;

    /// @notice ERC-20 transfer event; `from` is zero for a mint and `to` is zero for a burn.
    event Transfer(address indexed from, address indexed to, uint256 value);

    /// @notice ERC-20 approval event.
    event Approval(address indexed owner, address indexed spender, uint256 value);

    /// @notice Emitted when the identity registry is set.
    event IdentityRegistrySet(address indexed registry);

    /// @notice Emitted when the compliance contract is set.
    event ComplianceSet(address indexed compliance);

    /// @notice Emitted when transfers are paused by `agent`.
    event Paused(address indexed agent);

    /// @notice Emitted when transfers are unpaused by `agent`.
    event Unpaused(address indexed agent);

    /// @notice Emitted when `wallet` is frozen or unfrozen by `agent`.
    event AddressFrozen(address indexed wallet, bool frozen, address indexed agent);

    /// @notice Emitted, with `Transfer`, when `agent` forces a transfer.
    event ForcedTransfer(address indexed agent, address indexed from, address indexed to, uint256 value);

    /// @notice A required address was zero.
    error ZeroAddress();

    /// @notice Transfers are paused.
    error TokenPaused();

    /// @notice `wallet` is frozen.
    error WalletFrozen(address wallet);

    /// @notice `wallet` is not a verified investor.
    error NotVerified(address wallet);

    /// @notice The compliance rules reject this transfer.
    error ComplianceRejected(address from, address to, uint256 amount);

    /// @notice `account` holds less than `needed`.
    error InsufficientBalance(address account, uint256 balance, uint256 needed);

    /// @notice `spender` is approved for less than `needed`.
    error InsufficientAllowance(address spender, uint256 allowance, uint256 needed);

    /// @param initialOwner Governance account: appoints agents, sets registry and compliance.
    /// @param name_ Token name.
    /// @param symbol_ Token symbol.
    /// @param registry Identity registry.
    /// @param compliance_ Compliance contract (bind this token to it after deployment).
    constructor(
        address initialOwner,
        string memory name_,
        string memory symbol_,
        IdentityRegistry registry,
        Compliance compliance_
    ) AgentRole(initialOwner) {
        name = name_;
        symbol = symbol_;
        _setIdentityRegistry(registry);
        _setCompliance(compliance_);
    }

    // -------------------------------------------------------------------------------------
    // Governance
    // -------------------------------------------------------------------------------------

    /// @notice Replaces the identity registry.
    /// @param registry New registry.
    function setIdentityRegistry(IdentityRegistry registry) external onlyOwner {
        _setIdentityRegistry(registry);
    }

    /// @notice Replaces the compliance contract.
    /// @param compliance_ New compliance contract.
    function setCompliance(Compliance compliance_) external onlyOwner {
        _setCompliance(compliance_);
    }

    // -------------------------------------------------------------------------------------
    // Investor transfers
    // -------------------------------------------------------------------------------------

    /// @notice Sets how much `spender` may move from the caller's balance.
    /// @dev Not gated by pause, freeze or identity: an approval moves nothing, and every
    ///      check runs again when `transferFrom` is called.
    /// @param spender Account allowed to call `transferFrom`.
    /// @param value New allowance.
    /// @return Always true.
    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @notice Moves `value` bonds from the caller to `to`, if every transfer check passes.
    /// @param to Receiver; must be a verified investor.
    /// @param value Number of bonds.
    /// @return Always true; failures revert.
    function transfer(address to, uint256 value) external returns (bool) {
        _checkedTransfer(msg.sender, to, value);
        return true;
    }

    /// @notice Moves `value` bonds from `from` to `to` using the caller's allowance, if every
    ///         transfer check passes. The DvP contract settles the bond leg through this.
    /// @dev The checks are on `from` and `to`, never on the caller: the spender does not need
    ///      an identity because it never holds the bonds. An allowance of `type(uint256).max`
    ///      is not reduced.
    /// @param from Holder.
    /// @param to Receiver; must be a verified investor.
    /// @param value Number of bonds.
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
        _checkedTransfer(from, to, value);
        return true;
    }

    // -------------------------------------------------------------------------------------
    // Agent actions
    // -------------------------------------------------------------------------------------

    /// @notice Issues `value` bonds to `to`. The receiver must be verified and compliant.
    /// @param to Receiver.
    /// @param value Number of bonds.
    function mint(address to, uint256 value) external onlyAgent {
        if (to == address(0)) revert ZeroAddress();
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(address(0), to, value)) revert ComplianceRejected(address(0), to, value);
        totalSupply += value;
        // Cannot overflow: balanceOf[to] <= totalSupply, which was just checked not to overflow.
        unchecked {
            balanceOf[to] += value;
        }
        emit Transfer(address(0), to, value);
    }

    /// @notice Cancels `value` bonds held by `from` (for example at redemption). Bypasses
    ///         pause, freeze, identity and compliance checks.
    /// @param from Holder.
    /// @param value Number of bonds.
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

    /// @notice Moves `value` bonds from `from` to `to` without the holder's consent, for a
    ///         court order or a lost key. Bypasses pause, freezes and compliance rules, but
    ///         the receiver must still be a verified investor.
    /// @param from Holder.
    /// @param to Receiver; must be a verified investor.
    /// @param value Number of bonds.
    /// @return Always true; failures revert.
    function forcedTransfer(address from, address to, uint256 value) external onlyAgent returns (bool) {
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        _move(from, to, value);
        emit ForcedTransfer(msg.sender, from, to, value);
        return true;
    }

    /// @notice Blocks all investor transfers.
    function pause() external onlyAgent {
        paused = true;
        emit Paused(msg.sender);
    }

    /// @notice Allows investor transfers again.
    function unpause() external onlyAgent {
        paused = false;
        emit Unpaused(msg.sender);
    }

    /// @notice Freezes or unfreezes `wallet`. A frozen wallet can neither send nor receive.
    /// @param wallet Wallet to change.
    /// @param frozen True to freeze.
    function setAddressFrozen(address wallet, bool frozen) external onlyAgent {
        isFrozen[wallet] = frozen;
        emit AddressFrozen(wallet, frozen, msg.sender);
    }

    // -------------------------------------------------------------------------------------
    // Internals
    // -------------------------------------------------------------------------------------

    /// @dev The ERC-3643 transfer rule. Order: token state, wallets, identity, offering rules,
    ///      then the balance move. Only the receiver's identity is checked, as in the standard:
    ///      a holder whose verification lapsed can still sell to a verified investor.
    function _checkedTransfer(address from, address to, uint256 value) private {
        if (paused) revert TokenPaused();
        if (isFrozen[from]) revert WalletFrozen(from);
        if (isFrozen[to]) revert WalletFrozen(to);
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(from, to, value)) revert ComplianceRejected(from, to, value);
        _move(from, to, value);
    }

    /// @dev Moves balances and emits `Transfer`. `to` is never zero here: every caller has
    ///      already required `to` to be verified, and the registry never verifies zero.
    function _move(address from, address to, uint256 value) private {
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

    function _setIdentityRegistry(IdentityRegistry registry) private {
        if (address(registry) == address(0)) revert ZeroAddress();
        identityRegistry = registry;
        emit IdentityRegistrySet(address(registry));
    }

    function _setCompliance(Compliance compliance_) private {
        if (address(compliance_) == address(0)) revert ZeroAddress();
        compliance = compliance_;
        emit ComplianceSet(address(compliance_));
    }
}
