// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title Deployment probe
/// @notice A throwaway contract used to prove the deployment workflow works on a network:
///         deploy it, then read back the value it was given.
contract Probe {
    /// @notice The value passed at deployment.
    uint256 public value;

    /// @param value_ Any known value; the deploy script reads it back.
    constructor(uint256 value_) {
        value = value_;
    }
}
