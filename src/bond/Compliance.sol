// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {TwoStepOwned} from "../access/TwoStepOwned.sol";
import {IdentityRegistry} from "./IdentityRegistry.sol";

/// @dev The one token function compliance needs.
interface IBalanceOf {
    function balanceOf(address account) external view returns (uint256);
}

/// @title Bond compliance rules
/// @notice Offering rules checked on every transfer and mint, separate from "is this investor
///         verified": blocked countries, and a maximum holding per wallet.
/// @dev Simplified from ERC-3643: one contract with two built-in rules and a view-only
///      `canTransfer`, instead of pluggable modules with `transferred`/`created`/`destroyed`
///      hooks. Both rules are stateless (they read the registry and the token), so no hooks
///      are needed. See docs/decisions.md.
contract Compliance is TwoStepOwned {
    /// @notice Registry used to look up the receiver's country.
    IdentityRegistry public immutable identityRegistry;

    /// @notice Token these rules apply to; set once with `bindToken`.
    address public token;

    /// @notice Countries whose investors may not receive the bond.
    mapping(uint16 country => bool) public isCountryBlocked;

    /// @notice Largest balance one wallet may hold; 0 means no limit.
    uint256 public maxBalance;

    /// @notice Emitted when the token is bound.
    event TokenBound(address indexed token);

    /// @notice Emitted when a country is blocked or unblocked.
    event CountryBlockedSet(uint16 indexed country, bool blocked);

    /// @notice Emitted when the per-wallet maximum changes.
    event MaxBalanceSet(uint256 maxBalance);

    /// @notice A required address was zero.
    error ZeroAddress();

    /// @notice The token is already bound.
    error TokenAlreadyBound();

    /// @param initialOwner Governance account that sets the rules.
    /// @param registry Identity registry the bond token uses.
    constructor(address initialOwner, IdentityRegistry registry) TwoStepOwned(initialOwner) {
        if (address(registry) == address(0)) revert ZeroAddress();
        identityRegistry = registry;
    }

    /// @notice Binds the token whose balances the holding limit reads. One time only.
    /// @param token_ Bond token address.
    function bindToken(address token_) external onlyOwner {
        if (token_ == address(0)) revert ZeroAddress();
        if (token != address(0)) revert TokenAlreadyBound();
        token = token_;
        emit TokenBound(token_);
    }

    /// @notice Blocks or unblocks a country.
    /// @param country ISO 3166-1 numeric country code.
    /// @param blocked True to block.
    function setCountryBlocked(uint16 country, bool blocked) external onlyOwner {
        isCountryBlocked[country] = blocked;
        emit CountryBlockedSet(country, blocked);
    }

    /// @notice Sets the largest balance one wallet may hold. Existing larger balances are not
    ///         touched; they just cannot receive more.
    /// @param maxBalance_ New limit; 0 removes it.
    function setMaxBalance(uint256 maxBalance_) external onlyOwner {
        maxBalance = maxBalance_;
        emit MaxBalanceSet(maxBalance_);
    }

    /// @notice Whether moving `amount` from `from` to `to` satisfies the offering rules.
    /// @dev Never reverts for a bound token; an unbound token fails closed (returns false).
    ///      `from` is zero for a mint. A self-transfer does not raise the balance, so the
    ///      holding limit does not apply to it.
    /// @param from Sender, or zero for a mint.
    /// @param to Receiver.
    /// @param amount Token amount.
    /// @return True if the transfer is allowed.
    function canTransfer(address from, address to, uint256 amount) external view returns (bool) {
        address token_ = token;
        if (token_ == address(0)) return false;
        if (isCountryBlocked[identityRegistry.investorCountry(to)]) return false;
        uint256 max = maxBalance;
        if (max != 0 && from != to) {
            uint256 balance = IBalanceOf(token_).balanceOf(to);
            if (amount > max || balance > max - amount) return false;
        }
        return true;
    }
}
