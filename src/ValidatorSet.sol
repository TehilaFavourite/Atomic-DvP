// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title QBFT validator set
/// @notice Holds the validator set that Besu reads, through `getValidators()`, to decide
///         which nodes may propose and sign each block.
/// @dev Deployed in the genesis `alloc`: no constructor runs, so all initial state is
///      written directly into storage and the contract must not use immutables.
///      Deliberately not upgradeable.
contract ValidatorSet {
    /// @notice Smallest allowed validator set: QBFT with 4 validators tolerates 1 faulty node.
    uint256 public constant MIN_VALIDATORS = 4;

    /// @notice Largest allowed validator set, keeping `getValidators()` cheap for Besu.
    uint256 public constant MAX_VALIDATORS = 32;

    /// @notice Account allowed to add and remove validators and to start an ownership transfer.
    address public owner;

    /// @notice Account nominated as the next owner; zero when no transfer is in progress.
    address public pendingOwner;

    /// @dev Current validators, in no particular order. Besu sorts the list itself.
    address[] private _validators;

    /// @dev Index of each validator in `_validators`, plus one. Zero means "not a validator".
    mapping(address validator => uint256 indexPlusOne) private _indexPlusOne;

    /// @notice Emitted when `validator` joins the set.
    event ValidatorAdded(address indexed validator);

    /// @notice Emitted when `validator` leaves the set.
    event ValidatorRemoved(address indexed validator);

    /// @notice Emitted when the owner nominates `newOwner` as the next owner.
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);

    /// @notice Emitted when `newOwner` accepts ownership from `previousOwner`.
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    /// @notice The caller is not the owner.
    error NotOwner(address caller);

    /// @notice The caller is not the pending owner.
    error NotPendingOwner(address caller);

    /// @notice The zero address cannot be a validator or an owner.
    error ZeroAddress();

    /// @notice `validator` is already in the set.
    error AlreadyValidator(address validator);

    /// @notice `validator` is not in the set.
    error NotValidator(address validator);

    /// @notice Removing a validator would leave fewer than `MIN_VALIDATORS`.
    error AtMinimum();

    /// @notice Adding a validator would exceed `MAX_VALIDATORS`.
    error AtMaximum();

    /// @dev Restricts a function to the current owner.
    modifier onlyOwner() {
        _checkOwner();
        _;
    }

    /// @notice Returns the current validator addresses. Besu calls this to find the validators
    ///         for the next block.
    /// @dev Must never revert: if it does, no node can determine the validator set and the chain
    ///      halts. It reads storage only, has no access control and no checks.
    /// @return The validator addresses, in storage order.
    function getValidators() external view returns (address[] memory) {
        return _validators;
    }

    /// @notice Adds `validator` to the set. Takes effect from the block after the one that
    ///         includes this call.
    /// @dev The node for `validator` must already be running and synced: once added, it is
    ///      counted in the quorum whether or not it is online.
    /// @param validator Account address derived from the new validator's node key.
    function addValidator(address validator) external onlyOwner {
        if (validator == address(0)) revert ZeroAddress();
        if (_indexPlusOne[validator] != 0) revert AlreadyValidator(validator);
        if (_validators.length >= MAX_VALIDATORS) revert AtMaximum();

        _validators.push(validator);
        _indexPlusOne[validator] = _validators.length;

        emit ValidatorAdded(validator);
    }

    /// @notice Removes `validator` from the set. Takes effect from the block after the one that
    ///         includes this call.
    /// @dev Swap-and-pop: the last validator moves into the removed validator's position, so the
    ///      order of `getValidators()` changes. Besu sorts the list, so order does not matter.
    /// @param validator Account address of the validator to remove.
    function removeValidator(address validator) external onlyOwner {
        uint256 indexPlusOne = _indexPlusOne[validator];
        if (indexPlusOne == 0) revert NotValidator(validator);
        uint256 length = _validators.length;
        if (length <= MIN_VALIDATORS) revert AtMinimum();

        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = length - 1;
        if (index != lastIndex) {
            address last = _validators[lastIndex];
            _validators[index] = last;
            _indexPlusOne[last] = indexPlusOne;
        }
        _validators.pop();
        delete _indexPlusOne[validator];

        emit ValidatorRemoved(validator);
    }

    /// @dev Reverts with `NotOwner` unless the caller is the owner.
    function _checkOwner() private view {
        if (msg.sender != owner) revert NotOwner(msg.sender);
    }
}
