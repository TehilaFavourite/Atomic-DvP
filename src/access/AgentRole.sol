// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {TwoStepOwned} from "./TwoStepOwned.sol";

/// @title Agent role
/// @notice Adds a set of agents: operational accounts the owner appoints and can dismiss.
///         The owner (governance) decides who is an agent; agents do the day-to-day work.
/// @dev The owner is not an agent unless it appoints itself. A lost or stolen agent key is
///      handled by the owner removing it and appointing a new one.
abstract contract AgentRole is TwoStepOwned {
    /// @notice Whether an account is currently an agent.
    mapping(address account => bool) public isAgent;

    /// @notice Emitted when `agent` is appointed.
    event AgentAdded(address indexed agent);

    /// @notice Emitted when `agent` is dismissed.
    event AgentRemoved(address indexed agent);

    /// @notice The caller is not an agent.
    error NotAgent(address caller);

    /// @notice The zero address cannot be an agent.
    error ZeroAgent();

    /// @notice `agent` already has the role.
    error AlreadyAgent(address agent);

    /// @notice `agent` does not have the role.
    error AgentNotFound(address agent);

    /// @param initialOwner First owner; appoints the agents.
    constructor(address initialOwner) TwoStepOwned(initialOwner) {}

    /// @dev Restricts a function to agents.
    modifier onlyAgent() {
        if (!isAgent[msg.sender]) revert NotAgent(msg.sender);
        _;
    }

    /// @notice Appoints `agent`.
    /// @param agent Account to appoint.
    function addAgent(address agent) external onlyOwner {
        if (agent == address(0)) revert ZeroAgent();
        if (isAgent[agent]) revert AlreadyAgent(agent);
        isAgent[agent] = true;
        emit AgentAdded(agent);
    }

    /// @notice Dismisses `agent`.
    /// @param agent Account to dismiss.
    function removeAgent(address agent) external onlyOwner {
        if (!isAgent[agent]) revert AgentNotFound(agent);
        isAgent[agent] = false;
        emit AgentRemoved(agent);
    }
}
