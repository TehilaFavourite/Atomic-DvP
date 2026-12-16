// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {Compliance} from "../../src/bond/Compliance.sol";
import {BondToken} from "../../src/bond/BondToken.sol";

/// @notice Deploys registry, compliance and bond the way the deployment script will, with
///         separate governance and agent accounts and two verified investors.
abstract contract BondFixture is Test {
    uint16 internal constant GB = 826;
    uint16 internal constant US = 840;
    uint16 internal constant KP = 408;

    address internal governance = makeAddr("governance");
    address internal kycAgent = makeAddr("kycAgent");
    address internal tokenAgent = makeAddr("tokenAgent");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal mallory = makeAddr("mallory (unverified)");

    IdentityRegistry internal registry;
    Compliance internal compliance;
    BondToken internal bond;
    uint64 internal kycExpiry;

    function _deployBond() internal {
        vm.warp(1_800_000_000);
        kycExpiry = uint64(block.timestamp + 365 days);

        registry = new IdentityRegistry(governance);
        compliance = new Compliance(governance, registry);
        bond = new BondToken(governance, "UK Gilt 4.25% 2034", "GILT34", registry, compliance);

        vm.startPrank(governance);
        compliance.bindToken(address(bond));
        registry.addAgent(kycAgent);
        bond.addAgent(tokenAgent);
        vm.stopPrank();

        vm.startPrank(kycAgent);
        registry.registerIdentity(alice, GB, kycExpiry);
        registry.registerIdentity(bob, GB, kycExpiry);
        vm.stopPrank();
    }
}
