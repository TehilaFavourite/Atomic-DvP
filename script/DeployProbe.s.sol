// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {Probe} from "./Probe.sol";

/// @notice Deploys the Probe test contract. scripts/deploy-probe.sh runs this with the
///         deployer keystore, then checks the deployed code and reads the value back.
/// @dev Input (environment): `PROBE_VALUE`.
contract DeployProbe is Script {
    function run() external returns (Probe probe) {
        uint256 value = vm.envUint("PROBE_VALUE");
        vm.broadcast();
        probe = new Probe(value);
    }
}
