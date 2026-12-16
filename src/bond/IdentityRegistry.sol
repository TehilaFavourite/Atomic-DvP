// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AgentRole} from "../access/AgentRole.sol";

/// @title Identity registry
/// @notice Records which wallets belong to investors who passed KYC, their country, and when
///         that verification expires. The bond token asks `isVerified` before crediting a wallet.
/// @dev Simplified from ERC-3643: an agent (the KYC provider's key) attests directly, instead
///      of the registry verifying signed ONCHAINID claims against trusted-issuer and
///      claim-topic registries. See docs/decisions.md.
contract IdentityRegistry is AgentRole {
    /// @dev One storage slot per wallet.
    struct Identity {
        bool registered;
        uint16 country;
        uint64 expiry;
    }

    mapping(address wallet => Identity) private _identities;

    /// @notice Emitted when `wallet` is registered.
    event IdentityRegistered(address indexed wallet, uint16 country, uint64 expiry);

    /// @notice Emitted when `wallet` is removed.
    event IdentityRemoved(address indexed wallet);

    /// @notice Emitted when the country of `wallet` changes.
    event CountryUpdated(address indexed wallet, uint16 country);

    /// @notice Emitted when the verification expiry of `wallet` changes.
    event ExpiryUpdated(address indexed wallet, uint64 expiry);

    /// @notice The zero address cannot hold an identity.
    error ZeroWallet();

    /// @notice `wallet` is already registered.
    error AlreadyRegistered(address wallet);

    /// @notice `wallet` is not registered.
    error NotRegistered(address wallet);

    /// @notice The expiry must be in the future.
    error ExpiryNotInFuture(uint64 expiry);

    /// @param initialOwner Governance account that appoints and dismisses agents.
    constructor(address initialOwner) AgentRole(initialOwner) {}

    /// @notice Registers `wallet` as a verified investor.
    /// @param wallet Investor wallet.
    /// @param country ISO 3166-1 numeric country code.
    /// @param expiry Unix time after which the verification no longer counts.
    function registerIdentity(address wallet, uint16 country, uint64 expiry) external onlyAgent {
        if (wallet == address(0)) revert ZeroWallet();
        if (_identities[wallet].registered) revert AlreadyRegistered(wallet);
        if (expiry <= block.timestamp) revert ExpiryNotInFuture(expiry);
        _identities[wallet] = Identity({registered: true, country: country, expiry: expiry});
        emit IdentityRegistered(wallet, country, expiry);
    }

    /// @notice Removes `wallet`. It can no longer receive bonds; tokens it holds stay put
    ///         until transferred out or moved by a token agent.
    /// @param wallet Investor wallet.
    function deleteIdentity(address wallet) external onlyAgent {
        if (!_identities[wallet].registered) revert NotRegistered(wallet);
        delete _identities[wallet];
        emit IdentityRemoved(wallet);
    }

    /// @notice Changes the country of `wallet`.
    /// @param wallet Investor wallet.
    /// @param country ISO 3166-1 numeric country code.
    function updateCountry(address wallet, uint16 country) external onlyAgent {
        if (!_identities[wallet].registered) revert NotRegistered(wallet);
        _identities[wallet].country = country;
        emit CountryUpdated(wallet, country);
    }

    /// @notice Renews (or shortens) the verification of `wallet`.
    /// @param wallet Investor wallet.
    /// @param expiry New expiry; must be in the future. Use `deleteIdentity` to revoke.
    function updateExpiry(address wallet, uint64 expiry) external onlyAgent {
        if (!_identities[wallet].registered) revert NotRegistered(wallet);
        if (expiry <= block.timestamp) revert ExpiryNotInFuture(expiry);
        _identities[wallet].expiry = expiry;
        emit ExpiryUpdated(wallet, expiry);
    }

    /// @notice Whether `wallet` has a record, expired or not.
    /// @param wallet Wallet to check.
    /// @return True if registered.
    function contains(address wallet) external view returns (bool) {
        return _identities[wallet].registered;
    }

    /// @notice Whether `wallet` may receive bonds now: registered and not expired.
    /// @dev Evaluated at call time, so a verification that lapses between a trade being agreed
    ///      and settled fails at settlement.
    /// @param wallet Wallet to check.
    /// @return True if registered and `block.timestamp < expiry`.
    function isVerified(address wallet) external view returns (bool) {
        Identity storage id = _identities[wallet];
        return id.registered && block.timestamp < id.expiry;
    }

    /// @notice Country of `wallet`, or 0 if it is not registered.
    /// @param wallet Wallet to check.
    /// @return ISO 3166-1 numeric country code.
    function investorCountry(address wallet) external view returns (uint16) {
        return _identities[wallet].country;
    }

    /// @notice Expiry of the verification of `wallet`, or 0 if it is not registered.
    /// @param wallet Wallet to check.
    /// @return Unix time.
    function expiryOf(address wallet) external view returns (uint64) {
        return _identities[wallet].expiry;
    }
}
