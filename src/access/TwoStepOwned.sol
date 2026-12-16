// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title Two-step ownership
/// @notice Base for contracts with a single owner (in this project: the governance timelock
///         or Safe). Ownership moves only when the nominated account accepts it, and it can
///         never be renounced.
/// @dev Same rules as `ValidatorSet`, which keeps its own copy because it lives in genesis
///      and must not depend on a constructor.
abstract contract TwoStepOwned {
    /// @notice Account allowed to call `onlyOwner` functions.
    address public owner;

    /// @notice Account nominated as the next owner; zero when no transfer is in progress.
    address public pendingOwner;

    /// @notice Emitted when the owner nominates `newOwner` (zero cancels a nomination).
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);

    /// @notice Emitted when `newOwner` accepts ownership from `previousOwner`.
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    /// @notice The caller is not the owner.
    error NotOwner(address caller);

    /// @notice The caller is not the pending owner.
    error NotPendingOwner(address caller);

    /// @notice The initial owner cannot be the zero address.
    error ZeroOwner();

    /// @dev Restricts a function to the current owner.
    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    /// @param initialOwner First owner. Must not be zero, since ownership cannot be recovered.
    constructor(address initialOwner) {
        if (initialOwner == address(0)) revert ZeroOwner();
        owner = initialOwner;
        emit OwnershipTransferred(address(0), initialOwner);
    }

    /// @notice Nominates `newOwner` as the next owner, or cancels a nomination with zero.
    /// @param newOwner Account that must call `acceptOwnership`, or `address(0)` to cancel.
    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Completes an ownership transfer. Only the pending owner can call it.
    /// @dev Rejects a zero pending owner so `owner` can never become zero.
    function acceptOwnership() external {
        address pending = pendingOwner;
        if (pending == address(0) || msg.sender != pending) revert NotPendingOwner(msg.sender);
        address previous = owner;
        owner = msg.sender;
        delete pendingOwner;
        emit OwnershipTransferred(previous, msg.sender);
    }
}
