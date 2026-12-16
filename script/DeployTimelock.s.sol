// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Deploys the governance timelock: the Safe is the only proposer and canceller,
///         anyone may execute a ready operation, and the timelock administers itself.
/// @dev Inputs (environment): `SAFE` (address) and `TIMELOCK_MIN_DELAY` (seconds), which
///      scripts/deploy-governance.sh reads from network/config/<network>.json.
///      The deployer is passed as the optional setup admin and renounces that role in the
///      next transaction, as docs/m0-tasks.md specifies; the script then checks every role.
contract DeployTimelock is Script {
    error BadRoleSetup(string what);

    function run() external returns (TimelockController timelock) {
        address safe = vm.envAddress("SAFE");
        uint256 minDelay = vm.envUint("TIMELOCK_MIN_DELAY");

        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        executors[0] = address(0); // open executor

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        timelock = new TimelockController(minDelay, proposers, executors, deployer);
        timelock.renounceRole(timelock.DEFAULT_ADMIN_ROLE(), deployer);
        vm.stopBroadcast();

        bytes32 admin = timelock.DEFAULT_ADMIN_ROLE();
        if (timelock.getMinDelay() != minDelay) revert BadRoleSetup("min delay");
        if (!timelock.hasRole(timelock.PROPOSER_ROLE(), safe)) revert BadRoleSetup("safe is not proposer");
        if (!timelock.hasRole(timelock.CANCELLER_ROLE(), safe)) revert BadRoleSetup("safe is not canceller");
        if (!timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0))) revert BadRoleSetup("executor not open");
        if (!timelock.hasRole(admin, address(timelock))) revert BadRoleSetup("timelock is not its own admin");
        if (timelock.hasRole(admin, deployer)) revert BadRoleSetup("deployer is still admin");
        if (timelock.hasRole(timelock.PROPOSER_ROLE(), deployer)) revert BadRoleSetup("deployer is proposer");
        if (timelock.hasRole(timelock.CANCELLER_ROLE(), deployer)) revert BadRoleSetup("deployer is canceller");
    }
}
