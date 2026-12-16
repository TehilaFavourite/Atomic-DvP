// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BondFixture} from "./BondFixture.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {AgentRole} from "../../src/access/AgentRole.sol";

contract IdentityRegistryTest is BondFixture {
    address internal carol = makeAddr("carol");

    function setUp() public {
        _deployBond();
    }

    function test_registerIdentity_storesRecordAndEmits() public {
        vm.expectEmit(address(registry));
        emit IdentityRegistry.IdentityRegistered(carol, US, kycExpiry);
        vm.prank(kycAgent);
        registry.registerIdentity(carol, US, kycExpiry);

        assertTrue(registry.contains(carol));
        assertTrue(registry.isVerified(carol));
        assertEq(registry.investorCountry(carol), US);
        assertEq(registry.expiryOf(carol), kycExpiry);
    }

    function test_registerIdentity_revertsForZeroDuplicateAndPastExpiry() public {
        vm.startPrank(kycAgent);
        vm.expectRevert(IdentityRegistry.ZeroWallet.selector);
        registry.registerIdentity(address(0), GB, kycExpiry);

        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.AlreadyRegistered.selector, alice));
        registry.registerIdentity(alice, GB, kycExpiry);

        uint64 nowTs = uint64(block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.ExpiryNotInFuture.selector, nowTs));
        registry.registerIdentity(carol, GB, nowTs);
        vm.stopPrank();
    }

    function test_onlyAgentCanWrite() public {
        vm.startPrank(governance);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, governance));
        registry.registerIdentity(carol, GB, kycExpiry);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, governance));
        registry.deleteIdentity(alice);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, governance));
        registry.updateCountry(alice, US);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, governance));
        registry.updateExpiry(alice, kycExpiry + 1);
        vm.stopPrank();
    }

    function test_isVerified_falseForUnknownWalletAndZero() public view {
        assertFalse(registry.isVerified(mallory));
        assertFalse(registry.isVerified(address(0)));
        assertFalse(registry.contains(mallory));
        assertEq(registry.investorCountry(mallory), 0);
    }

    function test_isVerified_expiresExactlyAtExpiry() public {
        vm.warp(kycExpiry - 1);
        assertTrue(registry.isVerified(alice));
        vm.warp(kycExpiry);
        assertFalse(registry.isVerified(alice), "expiry is exclusive");
        assertTrue(registry.contains(alice), "the record remains, only verification lapses");
    }

    function test_updateExpiry_renewsLapsedVerification() public {
        vm.warp(kycExpiry + 1);
        assertFalse(registry.isVerified(alice));

        uint64 renewed = uint64(block.timestamp + 30 days);
        vm.expectEmit(address(registry));
        emit IdentityRegistry.ExpiryUpdated(alice, renewed);
        vm.prank(kycAgent);
        registry.updateExpiry(alice, renewed);
        assertTrue(registry.isVerified(alice));
    }

    function test_updateExpiry_revertsForPastOrUnknown() public {
        vm.startPrank(kycAgent);
        uint64 nowTs = uint64(block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.ExpiryNotInFuture.selector, nowTs));
        registry.updateExpiry(alice, nowTs);
        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.NotRegistered.selector, mallory));
        registry.updateExpiry(mallory, kycExpiry);
        vm.stopPrank();
    }

    function test_updateCountry_changesCountry() public {
        vm.expectEmit(address(registry));
        emit IdentityRegistry.CountryUpdated(alice, US);
        vm.prank(kycAgent);
        registry.updateCountry(alice, US);
        assertEq(registry.investorCountry(alice), US);

        vm.prank(kycAgent);
        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.NotRegistered.selector, mallory));
        registry.updateCountry(mallory, US);
    }

    function test_deleteIdentity_removesRecord() public {
        vm.expectEmit(address(registry));
        emit IdentityRegistry.IdentityRemoved(alice);
        vm.prank(kycAgent);
        registry.deleteIdentity(alice);

        assertFalse(registry.contains(alice));
        assertFalse(registry.isVerified(alice));
        assertEq(registry.investorCountry(alice), 0);

        vm.prank(kycAgent);
        vm.expectRevert(abi.encodeWithSelector(IdentityRegistry.NotRegistered.selector, alice));
        registry.deleteIdentity(alice);
    }

    function test_dismissedAgentCannotRegister() public {
        vm.prank(governance);
        registry.removeAgent(kycAgent);
        vm.prank(kycAgent);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, kycAgent));
        registry.registerIdentity(carol, GB, kycExpiry);
    }

    function testFuzz_isVerified_matchesExpiry(uint64 expiry, uint64 at) public {
        expiry = uint64(bound(expiry, block.timestamp + 1, type(uint64).max));
        vm.prank(kycAgent);
        registry.registerIdentity(carol, GB, expiry);
        vm.warp(at);
        assertEq(registry.isVerified(carol), at < expiry);
    }
}
