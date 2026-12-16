// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BondFixture} from "./BondFixture.sol";
import {Compliance} from "../../src/bond/Compliance.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {TwoStepOwned} from "../../src/access/TwoStepOwned.sol";

contract ComplianceTest is BondFixture {
    function setUp() public {
        _deployBond();
        vm.prank(tokenAgent);
        bond.mint(alice, 100);
    }

    function test_constructor_revertsForZeroRegistry() public {
        vm.expectRevert(Compliance.ZeroAddress.selector);
        new Compliance(governance, IdentityRegistry(address(0)));
    }

    function test_bindToken_onceOnlyAndOwnerOnly() public {
        Compliance fresh = new Compliance(governance, registry);
        assertFalse(fresh.canTransfer(alice, bob, 1), "unbound compliance fails closed");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, alice));
        fresh.bindToken(address(bond));

        vm.startPrank(governance);
        vm.expectRevert(Compliance.ZeroAddress.selector);
        fresh.bindToken(address(0));

        vm.expectEmit(address(fresh));
        emit Compliance.TokenBound(address(bond));
        fresh.bindToken(address(bond));
        assertEq(fresh.token(), address(bond));
        assertTrue(fresh.canTransfer(alice, bob, 1));

        vm.expectRevert(Compliance.TokenAlreadyBound.selector);
        fresh.bindToken(address(1));
        vm.stopPrank();
    }

    function test_canTransfer_trueWithNoRules() public view {
        assertTrue(compliance.canTransfer(alice, bob, 100));
        assertTrue(compliance.canTransfer(address(0), bob, type(uint256).max));
    }

    function test_setCountryBlocked_blocksReceiverCountryOnly() public {
        vm.prank(kycAgent);
        registry.updateCountry(bob, KP);

        vm.expectEmit(address(compliance));
        emit Compliance.CountryBlockedSet(KP, true);
        vm.prank(governance);
        compliance.setCountryBlocked(KP, true);

        assertFalse(compliance.canTransfer(alice, bob, 1), "receiver in a blocked country");
        assertTrue(compliance.canTransfer(bob, alice, 1), "a holder in a blocked country can still exit");

        vm.prank(governance);
        compliance.setCountryBlocked(KP, false);
        assertTrue(compliance.canTransfer(alice, bob, 1));
    }

    function test_setMaxBalance_limitsReceiverBalance() public {
        vm.expectEmit(address(compliance));
        emit Compliance.MaxBalanceSet(60);
        vm.prank(governance);
        compliance.setMaxBalance(60);

        assertTrue(compliance.canTransfer(alice, bob, 60), "exactly at the limit");
        assertFalse(compliance.canTransfer(alice, bob, 61));

        vm.prank(alice);
        bond.transfer(bob, 50);
        assertTrue(compliance.canTransfer(alice, bob, 10));
        assertFalse(compliance.canTransfer(alice, bob, 11), "existing balance counts");
    }

    function test_maxBalance_doesNotApplyToSelfTransferOrOverflow() public {
        vm.prank(governance);
        compliance.setMaxBalance(60);
        // Alice already holds 100, above the limit set afterwards.
        assertTrue(compliance.canTransfer(alice, alice, 100), "a self-transfer adds nothing");
        assertFalse(compliance.canTransfer(bob, alice, 1), "but she cannot receive more");
        assertFalse(compliance.canTransfer(alice, bob, type(uint256).max), "no overflow, just false");
    }

    function test_rules_onlyOwner() public {
        vm.startPrank(tokenAgent);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, tokenAgent));
        compliance.setCountryBlocked(KP, true);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, tokenAgent));
        compliance.setMaxBalance(1);
        vm.stopPrank();
    }

    function testFuzz_canTransfer_maxBalance(uint256 max, uint256 held, uint256 amount) public {
        max = bound(max, 1, type(uint128).max);
        held = bound(held, 0, 100);
        vm.prank(alice);
        bond.transfer(bob, held);
        vm.prank(governance);
        compliance.setMaxBalance(max);

        bool expected = amount <= max && held <= max - amount;
        assertEq(compliance.canTransfer(alice, bob, amount), expected);
    }
}
