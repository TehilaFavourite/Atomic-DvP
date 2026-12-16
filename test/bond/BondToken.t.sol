// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BondFixture} from "./BondFixture.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {Compliance} from "../../src/bond/Compliance.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {AgentRole} from "../../src/access/AgentRole.sol";
import {TwoStepOwned} from "../../src/access/TwoStepOwned.sol";

contract BondTokenTest is BondFixture {
    address internal spender = makeAddr("spender (no identity)");

    function setUp() public {
        _deployBond();
        vm.prank(tokenAgent);
        bond.mint(alice, 100);
    }

    // --- metadata and setup ---------------------------------------------------------------

    function test_metadata() public view {
        assertEq(bond.name(), "UK Gilt 4.25% 2034");
        assertEq(bond.symbol(), "GILT34");
        assertEq(bond.decimals(), 0);
        assertEq(bond.totalSupply(), 100);
        assertEq(address(bond.identityRegistry()), address(registry));
        assertEq(address(bond.compliance()), address(compliance));
    }

    function test_constructor_revertsForZeroRegistryOrCompliance() public {
        vm.expectRevert(BondToken.ZeroAddress.selector);
        new BondToken(governance, "n", "s", IdentityRegistry(address(0)), compliance);
        vm.expectRevert(BondToken.ZeroAddress.selector);
        new BondToken(governance, "n", "s", registry, Compliance(address(0)));
    }

    // --- transfer: the ERC-3643 rule --------------------------------------------------------

    function test_transfer_betweenVerifiedInvestors() public {
        vm.expectEmit(address(bond));
        emit BondToken.Transfer(alice, bob, 40);
        vm.prank(alice);
        assertTrue(bond.transfer(bob, 40));

        assertEq(bond.balanceOf(alice), 60);
        assertEq(bond.balanceOf(bob), 40);
        assertEq(bond.totalSupply(), 100);
    }

    /// @dev The M2 headline test: a transfer to an unverified investor fails.
    function test_transfer_revertsToUnverifiedInvestor() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, mallory));
        bond.transfer(mallory, 1);
    }

    function test_transfer_revertsToZeroAddress() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, address(0)));
        bond.transfer(address(0), 1);
    }

    function test_transfer_revertsWhenReceiverVerificationExpired() public {
        vm.warp(kycExpiry);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, bob));
        bond.transfer(bob, 1);
    }

    function test_transfer_revertsWhenReceiverIdentityDeleted() public {
        vm.prank(kycAgent);
        registry.deleteIdentity(bob);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, bob));
        bond.transfer(bob, 1);
    }

    /// @dev As in ERC-3643, only the receiver's identity is checked: a holder whose
    ///      verification was removed can still sell out to a verified investor.
    function test_transfer_senderWithoutIdentityCanExit() public {
        vm.prank(kycAgent);
        registry.deleteIdentity(alice);
        vm.prank(alice);
        bond.transfer(bob, 100);
        assertEq(bond.balanceOf(bob), 100);
    }

    function test_transfer_revertsWhenComplianceRejects() public {
        vm.prank(governance);
        compliance.setMaxBalance(10);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.ComplianceRejected.selector, alice, bob, 11));
        bond.transfer(bob, 11);
    }

    function test_transfer_revertsWhenPaused() public {
        vm.expectEmit(address(bond));
        emit BondToken.Paused(tokenAgent);
        vm.prank(tokenAgent);
        bond.pause();

        vm.prank(alice);
        vm.expectRevert(BondToken.TokenPaused.selector);
        bond.transfer(bob, 1);

        vm.expectEmit(address(bond));
        emit BondToken.Unpaused(tokenAgent);
        vm.prank(tokenAgent);
        bond.unpause();
        vm.prank(alice);
        bond.transfer(bob, 1);
    }

    function test_transfer_revertsWhenSenderOrReceiverFrozen() public {
        vm.expectEmit(address(bond));
        emit BondToken.AddressFrozen(alice, true, tokenAgent);
        vm.prank(tokenAgent);
        bond.setAddressFrozen(alice, true);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.WalletFrozen.selector, alice));
        bond.transfer(bob, 1);

        vm.startPrank(tokenAgent);
        bond.setAddressFrozen(alice, false);
        bond.setAddressFrozen(bob, true);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.WalletFrozen.selector, bob));
        bond.transfer(bob, 1);
    }

    function test_transfer_revertsForInsufficientBalance() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientBalance.selector, alice, 100, 101));
        bond.transfer(bob, 101);
    }

    // --- approve and transferFrom -----------------------------------------------------------

    function test_transferFrom_spenderNeedsNoIdentity() public {
        vm.expectEmit(address(bond));
        emit BondToken.Approval(alice, spender, 30);
        vm.prank(alice);
        bond.approve(spender, 30);

        vm.prank(spender);
        assertTrue(bond.transferFrom(alice, bob, 20));
        assertEq(bond.balanceOf(bob), 20);
        assertEq(bond.allowance(alice, spender), 10);
    }

    function test_transferFrom_appliesTheSameChecksAsTransfer() public {
        vm.prank(alice);
        bond.approve(spender, 100);

        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, mallory));
        bond.transferFrom(alice, mallory, 1);

        vm.prank(tokenAgent);
        bond.setAddressFrozen(alice, true);
        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(BondToken.WalletFrozen.selector, alice));
        bond.transferFrom(alice, bob, 1);

        vm.startPrank(tokenAgent);
        bond.setAddressFrozen(alice, false);
        bond.pause();
        vm.stopPrank();
        vm.prank(spender);
        vm.expectRevert(BondToken.TokenPaused.selector);
        bond.transferFrom(alice, bob, 1);
        assertEq(bond.allowance(alice, spender), 100, "a reverted transfer spends no allowance");
    }

    function test_transferFrom_revertsForInsufficientAllowance() public {
        vm.prank(alice);
        bond.approve(spender, 5);
        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientAllowance.selector, spender, 5, 6));
        bond.transferFrom(alice, bob, 6);
    }

    function test_transferFrom_maxAllowanceIsNotReduced() public {
        vm.prank(alice);
        bond.approve(spender, type(uint256).max);
        vm.prank(spender);
        bond.transferFrom(alice, bob, 10);
        assertEq(bond.allowance(alice, spender), type(uint256).max);
    }

    // --- mint and burn ----------------------------------------------------------------------

    function test_mint_toVerifiedInvestor() public {
        vm.expectEmit(address(bond));
        emit BondToken.Transfer(address(0), bob, 7);
        vm.prank(tokenAgent);
        bond.mint(bob, 7);
        assertEq(bond.balanceOf(bob), 7);
        assertEq(bond.totalSupply(), 107);
    }

    function test_mint_revertsToUnverifiedZeroOrNonCompliant() public {
        vm.startPrank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, mallory));
        bond.mint(mallory, 1);
        vm.expectRevert(BondToken.ZeroAddress.selector);
        bond.mint(address(0), 1);
        vm.stopPrank();

        vm.prank(governance);
        compliance.setMaxBalance(5);
        vm.prank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(BondToken.ComplianceRejected.selector, address(0), bob, 6));
        bond.mint(bob, 6);
    }

    function test_mint_revertsOnSupplyOverflow() public {
        vm.prank(tokenAgent);
        vm.expectRevert();
        bond.mint(bob, type(uint256).max);
    }

    function test_burn_bypassesFreezeAndIdentity() public {
        vm.prank(kycAgent);
        registry.deleteIdentity(alice);
        vm.startPrank(tokenAgent);
        bond.setAddressFrozen(alice, true);
        bond.pause();

        vm.expectEmit(address(bond));
        emit BondToken.Transfer(alice, address(0), 30);
        bond.burn(alice, 30);
        vm.stopPrank();

        assertEq(bond.balanceOf(alice), 70);
        assertEq(bond.totalSupply(), 70);
    }

    function test_burn_revertsForInsufficientBalance() public {
        vm.prank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientBalance.selector, alice, 100, 101));
        bond.burn(alice, 101);
    }

    // --- forced transfer --------------------------------------------------------------------

    function test_forcedTransfer_bypassesPauseFreezeAndCompliance() public {
        vm.prank(governance);
        compliance.setMaxBalance(1);
        vm.startPrank(tokenAgent);
        bond.pause();
        bond.setAddressFrozen(alice, true);
        bond.setAddressFrozen(bob, true);

        vm.expectEmit(address(bond));
        emit BondToken.Transfer(alice, bob, 100);
        vm.expectEmit(address(bond));
        emit BondToken.ForcedTransfer(tokenAgent, alice, bob, 100);
        assertTrue(bond.forcedTransfer(alice, bob, 100));
        vm.stopPrank();

        assertEq(bond.balanceOf(alice), 0);
        assertEq(bond.balanceOf(bob), 100);
        assertEq(bond.totalSupply(), 100);
    }

    function test_forcedTransfer_stillRequiresVerifiedReceiver() public {
        vm.startPrank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, mallory));
        bond.forcedTransfer(alice, mallory, 1);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, address(0)));
        bond.forcedTransfer(alice, address(0), 1);
        vm.stopPrank();
    }

    function test_forcedTransfer_revertsForInsufficientBalance() public {
        vm.prank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientBalance.selector, alice, 100, 101));
        bond.forcedTransfer(alice, bob, 101);
    }

    // --- access control ---------------------------------------------------------------------

    function testFuzz_agentFunctions_revertForNonAgent(address caller) public {
        vm.assume(caller != tokenAgent);
        bytes memory err = abi.encodeWithSelector(AgentRole.NotAgent.selector, caller);
        vm.startPrank(caller);
        vm.expectRevert(err);
        bond.mint(alice, 1);
        vm.expectRevert(err);
        bond.burn(alice, 1);
        vm.expectRevert(err);
        bond.forcedTransfer(alice, bob, 1);
        vm.expectRevert(err);
        bond.pause();
        vm.expectRevert(err);
        bond.unpause();
        vm.expectRevert(err);
        bond.setAddressFrozen(alice, true);
        vm.stopPrank();
    }

    function test_setIdentityRegistryAndCompliance_ownerOnly() public {
        IdentityRegistry registry2 = new IdentityRegistry(governance);
        Compliance compliance2 = new Compliance(governance, registry2);

        vm.startPrank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, tokenAgent));
        bond.setIdentityRegistry(registry2);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, tokenAgent));
        bond.setCompliance(compliance2);
        vm.stopPrank();

        vm.startPrank(governance);
        vm.expectRevert(BondToken.ZeroAddress.selector);
        bond.setIdentityRegistry(IdentityRegistry(address(0)));
        vm.expectRevert(BondToken.ZeroAddress.selector);
        bond.setCompliance(Compliance(address(0)));

        vm.expectEmit(address(bond));
        emit BondToken.IdentityRegistrySet(address(registry2));
        bond.setIdentityRegistry(registry2);
        vm.expectEmit(address(bond));
        emit BondToken.ComplianceSet(address(compliance2));
        bond.setCompliance(compliance2);
        vm.stopPrank();

        // Bob is not in the new registry, so he is no longer a valid receiver.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, bob));
        bond.transfer(bob, 1);
    }

    // --- fuzz -------------------------------------------------------------------------------

    function testFuzz_transfer_conservesSupply(uint256 amount) public {
        amount = bound(amount, 0, 100);
        vm.prank(alice);
        bond.transfer(bob, amount);
        assertEq(bond.balanceOf(alice) + bond.balanceOf(bob), 100);
        assertEq(bond.totalSupply(), 100);
    }

    function testFuzz_transfer_neverReachesUnregisteredWallet(address to, uint256 amount) public {
        vm.assume(to != alice && to != bob);
        amount = bound(amount, 0, 100);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotVerified.selector, to));
        bond.transfer(to, amount);
    }
}
