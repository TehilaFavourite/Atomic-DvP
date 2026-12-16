// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title Sender recorder
/// @notice Records who called it. Used by scripts/test-permissioning.sh to show which
///         address a contract sees as `msg.sender`.
contract SenderRecorder {
    /// @notice The last account that called `poke`.
    address public lastSender;

    /// @notice Records the caller.
    function poke() external {
        lastSender = msg.sender;
    }
}

/// @title Open relay (test only, deliberately unsafe)
/// @notice Forwards any call from anyone. An EOA that delegates to this code with EIP-7702
///         lets any transaction sender make calls in its name. It exists only to test
///         whether Besu's account allowlist can be side-stepped that way; never delegate a
///         real account to it.
contract OpenRelay {
    /// @notice The forwarded call failed.
    error RelayFailed();

    /// @notice Calls `target` with `data`. When run as an EOA's delegated code, the target
    ///         sees that EOA as `msg.sender`.
    /// @param target Contract to call.
    /// @param data Calldata to forward.
    function run(address target, bytes calldata data) external {
        (bool ok,) = target.call(data);
        if (!ok) revert RelayFailed();
    }
}
