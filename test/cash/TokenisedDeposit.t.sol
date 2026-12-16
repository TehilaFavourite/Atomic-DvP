// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";
import {AgentRole} from "../../src/access/AgentRole.sol";

contract TokenisedDepositTest is Test {
    TokenisedDeposit internal cash;
    address internal governance = makeAddr("governance");
    address internal issuer = makeAddr("issuer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal mallory = makeAddr("mallory (not approved)");
    address internal spender = makeAddr("spender (not approved)");

    function setUp() public {
        cash = new TokenisedDeposit(governance, "Sterling Deposit Token", "GBPD");
        vm.prank(governance);
        cash.addAgent(issuer);
        vm.startPrank(issuer);
        cash.setAllowed(alice, true);
        cash.setAllowed(bob, true);
        cash.mint(alice, 1_000_00);
        vm.stopPrank();
    }

    function test_metadata() public view {
        assertEq(cash.name(), "Sterling Deposit Token");
        assertEq(cash.symbol(), "GBPD");
        assertEq(cash.decimals(), 2);
        assertEq(cash.totalSupply(), 1_000_00);
    }

    // --- allowlist --------------------------------------------------------------------------

    function test_setAllowed_approvesAndRemoves() public {
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.AllowedSet(mallory, true, issuer);
        vm.prank(issuer);
        cash.setAllowed(mallory, true);
        assertTrue(cash.isAllowed(mallory));

        vm.prank(issuer);
        cash.setAllowed(mallory, false);
        assertFalse(cash.isAllowed(mallory));
    }

    function test_setAllowed_revertsForZeroAddressAndNonIssuer() public {
        vm.prank(issuer);
        vm.expectRevert(TokenisedDeposit.ZeroAddress.selector);
        cash.setAllowed(address(0), true);

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, governance));
        cash.setAllowed(mallory, true);
    }

    // --- mint and burn ----------------------------------------------------------------------

    function test_mint_toApprovedAccount() public {
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.Transfer(address(0), bob, 500);
        vm.prank(issuer);
        cash.mint(bob, 500);
        assertEq(cash.balanceOf(bob), 500);
        assertEq(cash.totalSupply(), 1_000_00 + 500);
    }

    function test_mint_revertsToUnapprovedOrZero() public {
        vm.startPrank(issuer);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, mallory));
        cash.mint(mallory, 1);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, address(0)));
        cash.mint(address(0), 1);
        vm.stopPrank();
    }

    function test_mint_revertsOnSupplyOverflow() public {
        vm.prank(issuer);
        vm.expectRevert();
        cash.mint(bob, type(uint256).max);
    }

    function test_burn_reducesBalanceAndSupply() public {
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.Transfer(alice, address(0), 400);
        vm.prank(issuer);
        cash.burn(alice, 400);
        assertEq(cash.balanceOf(alice), 1_000_00 - 400);
        assertEq(cash.totalSupply(), 1_000_00 - 400);
    }

    function test_burn_worksOnRemovedAccount() public {
        vm.startPrank(issuer);
        cash.setAllowed(alice, false);
        cash.burn(alice, 1_000_00);
        vm.stopPrank();
        assertEq(cash.totalSupply(), 0);
    }

    function test_burn_revertsForInsufficientBalance() public {
        vm.prank(issuer);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.InsufficientBalance.selector, bob, 0, 1));
        cash.burn(bob, 1);
    }

    function testFuzz_mintBurnSetAllowed_revertForNonIssuer(address caller) public {
        vm.assume(caller != issuer);
        bytes memory err = abi.encodeWithSelector(AgentRole.NotAgent.selector, caller);
        vm.startPrank(caller);
        vm.expectRevert(err);
        cash.mint(alice, 1);
        vm.expectRevert(err);
        cash.burn(alice, 1);
        vm.expectRevert(err);
        cash.setAllowed(alice, false);
        vm.stopPrank();
    }

    // --- issuer key lost or stolen ------------------------------------------------------------

    /// @dev Lost key: governance appoints a replacement and operations continue. Nothing
    ///      depends on the old key.
    function test_issuerKeyLost_governanceAppointsReplacement() public {
        address issuer2 = makeAddr("issuer2");
        vm.startPrank(governance);
        cash.removeAgent(issuer);
        cash.addAgent(issuer2);
        vm.stopPrank();

        vm.prank(issuer2);
        cash.mint(bob, 100);
        assertEq(cash.balanceOf(bob), 100);
    }

    /// @dev Stolen key: once dismissed it can do nothing, and the replacement can burn what
    ///      the thief minted.
    function test_issuerKeyStolen_dismissedIssuerIsPowerlessAndMintIsReversible() public {
        address thief = makeAddr("thief");
        vm.startPrank(issuer); // the stolen key
        cash.setAllowed(thief, true);
        cash.mint(thief, 9_999_00);
        vm.stopPrank();

        address issuer2 = makeAddr("issuer2");
        vm.startPrank(governance);
        cash.removeAgent(issuer);
        cash.addAgent(issuer2);
        vm.stopPrank();

        vm.prank(issuer);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, issuer));
        cash.mint(thief, 1);

        vm.startPrank(issuer2);
        cash.setAllowed(thief, false);
        cash.burn(thief, 9_999_00);
        vm.stopPrank();
        assertEq(cash.totalSupply(), 1_000_00);
    }

    // --- transfers --------------------------------------------------------------------------

    function test_transfer_betweenApprovedAccounts() public {
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.Transfer(alice, bob, 250_00);
        vm.prank(alice);
        assertTrue(cash.transfer(bob, 250_00));
        assertEq(cash.balanceOf(alice), 750_00);
        assertEq(cash.balanceOf(bob), 250_00);
    }

    function test_transfer_revertsToUnapprovedAccount() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, mallory));
        cash.transfer(mallory, 1);
    }

    function test_transfer_revertsToZeroAddress() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, address(0)));
        cash.transfer(address(0), 1);
    }

    function test_transfer_revertsFromRemovedAccount() public {
        vm.prank(issuer);
        cash.setAllowed(alice, false);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, alice));
        cash.transfer(bob, 1);
        assertEq(cash.balanceOf(alice), 1_000_00, "the balance stays where it is");
    }

    function test_transfer_revertsForInsufficientBalance() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(TokenisedDeposit.InsufficientBalance.selector, alice, 1_000_00, 1_000_01)
        );
        cash.transfer(bob, 1_000_01);
    }

    function test_transferFrom_spenderNeedsNoApproval() public {
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.Approval(alice, spender, 300);
        vm.prank(alice);
        cash.approve(spender, 300);

        vm.prank(spender);
        assertTrue(cash.transferFrom(alice, bob, 200));
        assertEq(cash.balanceOf(bob), 200);
        assertEq(cash.allowance(alice, spender), 100);
    }

    function test_transferFrom_checksBothParties() public {
        vm.prank(alice);
        cash.approve(spender, 1000);

        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, mallory));
        cash.transferFrom(alice, mallory, 1);

        vm.prank(issuer);
        cash.setAllowed(alice, false);
        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, alice));
        cash.transferFrom(alice, bob, 1);
        assertEq(cash.allowance(alice, spender), 1000, "a reverted transfer spends no allowance");
    }

    function test_transferFrom_revertsForInsufficientAllowance() public {
        vm.prank(alice);
        cash.approve(spender, 5);
        vm.prank(spender);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.InsufficientAllowance.selector, spender, 5, 6));
        cash.transferFrom(alice, bob, 6);
    }

    function test_transferFrom_maxAllowanceIsNotReduced() public {
        vm.prank(alice);
        cash.approve(spender, type(uint256).max);
        vm.prank(spender);
        cash.transferFrom(alice, bob, 10);
        assertEq(cash.allowance(alice, spender), type(uint256).max);
    }

    function testFuzz_transfer_conservesSupply(uint256 amount) public {
        amount = bound(amount, 0, 1_000_00);
        vm.prank(alice);
        cash.transfer(bob, amount);
        assertEq(cash.balanceOf(alice) + cash.balanceOf(bob), 1_000_00);
        assertEq(cash.totalSupply(), 1_000_00);
    }

    function testFuzz_transfer_neverReachesUnapprovedAccount(address to, uint256 amount) public {
        vm.assume(to != alice && to != bob);
        amount = bound(amount, 0, 1_000_00);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, to));
        cash.transfer(to, amount);
    }
}
