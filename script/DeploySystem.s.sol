// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {IdentityRegistry} from "../src/bond/IdentityRegistry.sol";
import {Compliance} from "../src/bond/Compliance.sol";
import {BondToken} from "../src/bond/BondToken.sol";
import {TokenisedDeposit} from "../src/cash/TokenisedDeposit.sol";
import {DvP, ITransferFrom} from "../src/dvp/DvP.sol";

/// @notice Deploys the application contracts with the governance timelock as owner of each.
/// @dev Input (environment): `TIMELOCK`. The deployer ends up with no role on any contract:
///      binding the compliance contract and appointing agents are owner actions, which
///      scripts/deploy-system.sh sends through the Safe and timelock as one batch.
contract DeploySystem is Script {
    error WrongOwner(string what);

    function run()
        external
        returns (IdentityRegistry registry, Compliance compliance, BondToken bond, TokenisedDeposit cash, DvP dvp)
    {
        address timelock = vm.envAddress("TIMELOCK");

        vm.startBroadcast();
        registry = new IdentityRegistry(timelock);
        compliance = new Compliance(timelock, registry);
        bond = new BondToken(timelock, "UK Gilt 4.25% 2034", "GILT34", registry, compliance);
        cash = new TokenisedDeposit(timelock, "Sterling Deposit Token", "GBPD");
        dvp = new DvP(timelock, ITransferFrom(address(bond)), ITransferFrom(address(cash)));
        vm.stopBroadcast();

        if (registry.owner() != timelock) revert WrongOwner("registry");
        if (compliance.owner() != timelock) revert WrongOwner("compliance");
        if (bond.owner() != timelock) revert WrongOwner("bond");
        if (cash.owner() != timelock) revert WrongOwner("cash");
        if (dvp.owner() != timelock) revert WrongOwner("dvp");
    }
}
