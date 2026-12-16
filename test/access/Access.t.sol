// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {TwoStepOwned} from "../../src/access/TwoStepOwned.sol";
import {AgentRole} from "../../src/access/AgentRole.sol";

contract AgentHarness is AgentRole {
    uint256 public pokes;

    constructor(address o) AgentRole(o) {}

    function poke() external onlyAgent {
        ++pokes;
    }
}

/// @notice Tests for the shared TwoStepOwned and AgentRole bases, through a minimal harness.
contract AccessTest is Test {
    AgentHarness internal h;
    address internal owner = makeAddr("owner");
    address internal next = makeAddr("next");
    address internal agent = makeAddr("agent");

    function setUp() public {
        h = new AgentHarness(owner);
    }

    function test_constructor_setsOwnerAndEmits() public {
        vm.expectEmit();
        emit TwoStepOwned.OwnershipTransferred(address(0), owner);
        AgentHarness fresh = new AgentHarness(owner);
        assertEq(fresh.owner(), owner);
        assertEq(fresh.pendingOwner(), address(0));
    }

    function test_constructor_revertsForZeroOwner() public {
        vm.expectRevert(TwoStepOwned.ZeroOwner.selector);
        new AgentHarness(address(0));
    }

    function test_ownership_twoStepHandover() public {
        vm.prank(owner);
        h.transferOwnership(next);
        assertEq(h.owner(), owner);
        assertEq(h.pendingOwner(), next);

        vm.prank(next);
        h.acceptOwnership();
        assertEq(h.owner(), next);
        assertEq(h.pendingOwner(), address(0));

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, owner));
        h.addAgent(agent);
    }

    function test_ownership_zeroCancelsAndZeroCanNeverAccept() public {
        vm.startPrank(owner);
        h.transferOwnership(next);
        h.transferOwnership(address(0));
        vm.stopPrank();

        vm.prank(next);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotPendingOwner.selector, next));
        h.acceptOwnership();

        vm.prank(address(0));
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotPendingOwner.selector, address(0)));
        h.acceptOwnership();
        assertEq(h.owner(), owner);
    }

    function test_renounceOwnership_doesNotExist() public {
        vm.prank(owner);
        (bool ok,) = address(h).call(abi.encodeWithSignature("renounceOwnership()"));
        assertFalse(ok);
    }

    function testFuzz_transferOwnership_revertsForNonOwner(address caller) public {
        vm.assume(caller != owner);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, caller));
        h.transferOwnership(caller);
    }

    function test_addAgent_grantsRoleAndEmits() public {
        vm.expectEmit(address(h));
        emit AgentRole.AgentAdded(agent);
        vm.prank(owner);
        h.addAgent(agent);
        assertTrue(h.isAgent(agent));

        vm.prank(agent);
        h.poke();
        assertEq(h.pokes(), 1);
    }

    function test_addAgent_revertsForZeroDuplicateAndNonOwner() public {
        vm.startPrank(owner);
        vm.expectRevert(AgentRole.ZeroAgent.selector);
        h.addAgent(address(0));
        h.addAgent(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.AlreadyAgent.selector, agent));
        h.addAgent(agent);
        vm.stopPrank();

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(TwoStepOwned.NotOwner.selector, agent));
        h.addAgent(next);
    }

    /// @dev The lost-or-stolen-key path: governance dismisses the agent and it stops working.
    function test_removeAgent_revokesRole() public {
        vm.startPrank(owner);
        h.addAgent(agent);
        vm.expectEmit(address(h));
        emit AgentRole.AgentRemoved(agent);
        h.removeAgent(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.AgentNotFound.selector, agent));
        h.removeAgent(agent);
        vm.stopPrank();

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, agent));
        h.poke();
    }

    function test_ownerIsNotAnAgentByDefault() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AgentRole.NotAgent.selector, owner));
        h.poke();
    }
}
