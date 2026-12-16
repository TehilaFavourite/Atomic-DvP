// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {DvPFixture} from "./DvPFixture.sol";
import {DvP, ITransferFrom} from "../../src/dvp/DvP.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";

/// @notice Lifecycle and access tests for DvP. Settlement failure cases are in
///         DvP.failures.t.sol.
contract DvPTest is DvPFixture {
    function setUp() public {
        _deployAll();
    }

    // --- constructor --------------------------------------------------------------------------

    function test_constructor_setsTokens() public view {
        assertEq(address(dvp.bond()), address(bond));
        assertEq(address(dvp.cash()), address(cash));
        assertEq(dvp.owner(), governance);
    }

    function test_constructor_revertsForZeroToken() public {
        vm.expectRevert(DvP.ZeroAddress.selector);
        new DvP(governance, ITransferFrom(address(0)), ITransferFrom(address(cash)));
        vm.expectRevert(DvP.ZeroAddress.selector);
        new DvP(governance, ITransferFrom(address(bond)), ITransferFrom(address(0)));
    }

    // --- propose ------------------------------------------------------------------------------

    function test_propose_byOperatorStoresInstructionAndEmits() public {
        vm.expectEmit(address(dvp));
        emit DvP.InstructionProposed(ID, alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry, operator);
        _propose(ID);

        DvP.Instruction memory ins = dvp.getInstruction(ID);
        assertEq(ins.seller, alice);
        assertEq(ins.buyer, bob);
        assertEq(ins.bondAmount, BOND_AMOUNT);
        assertEq(ins.cashAmount, CASH_AMOUNT);
        assertEq(ins.expiry, expiry);
        assertEq(uint8(ins.state), uint8(DvP.State.Proposed));
        assertFalse(ins.sellerAffirmed);
        assertFalse(ins.buyerAffirmed);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Proposed));
    }

    function test_propose_byPartyDoesNotAffirm() public {
        vm.prank(alice);
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        assertFalse(dvp.getInstruction(ID).sellerAffirmed, "proposing is not affirming");

        vm.prank(bob);
        dvp.propose(
            keccak256("trade-2"),
            _so(keccak256("trade-2")),
            _bo(keccak256("trade-2")),
            alice,
            bob,
            BOND_AMOUNT,
            CASH_AMOUNT,
            expiry
        );
    }

    function test_propose_revertsForStranger() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotPartyOrOperator.selector, stranger));
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
    }

    function test_propose_revertsForInvalidParties() public {
        vm.startPrank(operator);
        vm.expectRevert(DvP.InvalidParties.selector);
        dvp.propose(ID, _so(ID), _bo(ID), address(0), bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.expectRevert(DvP.InvalidParties.selector);
        dvp.propose(ID, _so(ID), _bo(ID), alice, address(0), BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.expectRevert(DvP.InvalidParties.selector);
        dvp.propose(ID, _so(ID), _bo(ID), alice, alice, BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.stopPrank();
    }

    function test_propose_revertsForZeroAmounts() public {
        vm.startPrank(operator);
        vm.expectRevert(DvP.ZeroAmount.selector);
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, 0, CASH_AMOUNT, expiry);
        vm.expectRevert(DvP.ZeroAmount.selector);
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, 0, expiry);
        vm.stopPrank();
    }

    function test_propose_revertsForExpiryNotInFuture() public {
        uint64 nowTs = uint64(block.timestamp);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.ExpiryNotInFuture.selector, nowTs));
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, nowTs);
    }

    /// @dev The idempotency guard the M5 service relies on: an id can never be used twice,
    ///      whatever state the first instruction reached.
    function test_propose_revertsForDuplicateIdInEveryState() public {
        _propose(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionExists.selector, ID));
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);

        vm.prank(alice);
        dvp.cancel(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionExists.selector, ID));
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);

        bytes32 id2 = keccak256("trade-2");
        _proposeAndAffirm(id2);
        dvp.settle(id2);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionExists.selector, id2));
        dvp.propose(id2, _so(id2), _bo(id2), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
    }

    // --- affirm -------------------------------------------------------------------------------

    function test_affirm_oneSideKeepsProposed() public {
        _propose(ID);
        vm.expectEmit(address(dvp));
        emit DvP.InstructionAffirmed(ID, alice, false);
        vm.prank(alice);
        dvp.affirm(ID);

        DvP.Instruction memory ins = dvp.getInstruction(ID);
        assertTrue(ins.sellerAffirmed);
        assertFalse(ins.buyerAffirmed);
        assertEq(uint8(ins.state), uint8(DvP.State.Proposed));
    }

    function test_affirm_bothSidesBecomesAffirmed_eitherOrder() public {
        _propose(ID);
        vm.prank(bob);
        dvp.affirm(ID);
        vm.expectEmit(address(dvp));
        emit DvP.InstructionAffirmed(ID, alice, true);
        vm.prank(alice);
        dvp.affirm(ID);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Affirmed));
    }

    function test_affirm_revertsForNonPartyIncludingOperator() public {
        _propose(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotParty.selector, ID, operator));
        dvp.affirm(ID);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotParty.selector, ID, stranger));
        dvp.affirm(ID);
    }

    function test_affirm_revertsWhenAffirmedTwiceBySameParty() public {
        _propose(ID);
        vm.startPrank(alice);
        dvp.affirm(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.AlreadyAffirmed.selector, ID, alice));
        dvp.affirm(ID);
        vm.stopPrank();
    }

    function test_affirm_revertsForUnknownInstruction() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.None));
        dvp.affirm(ID);
    }

    // --- settle: happy path -------------------------------------------------------------------

    function test_settle_movesBothLegsAndEmits() public {
        _proposeAndAffirm(ID);

        vm.expectEmit(address(bond));
        emit BondToken.Transfer(alice, bob, BOND_AMOUNT);
        vm.expectEmit(address(cash));
        emit TokenisedDeposit.Transfer(bob, alice, CASH_AMOUNT);
        vm.expectEmit(address(dvp));
        emit DvP.InstructionSettled(ID, stranger);
        vm.prank(stranger);
        dvp.settle(ID);

        _assertSettledOnce();
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Settled));
        assertEq(bond.balanceOf(address(dvp)), 0, "the contract never holds bonds");
        assertEq(cash.balanceOf(address(dvp)), 0, "the contract never holds cash");
    }

    function test_settle_revertsWhenOnlyProposedOrHalfAffirmed() public {
        _propose(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Proposed));
        dvp.settle(ID);

        vm.prank(alice);
        dvp.affirm(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Proposed));
        dvp.settle(ID);
        _assertNothingMoved();
    }

    function test_settle_revertsForUnknownInstruction() public {
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.None));
        dvp.settle(ID);
    }

    /// @dev The DvP contract holds no identity and is not a bank customer; it only spends
    ///      allowances.
    function test_settle_dvpContractNeedsNoIdentityOrAllowlistEntry() public {
        assertFalse(registry.isVerified(address(dvp)));
        assertFalse(cash.isAllowed(address(dvp)));
        _proposeAndAffirm(ID);
        dvp.settle(ID);
        _assertSettledOnce();
    }

    // --- cancel -------------------------------------------------------------------------------

    function test_cancel_byEitherPartyWhileProposed() public {
        _propose(ID);
        vm.expectEmit(address(dvp));
        emit DvP.InstructionCancelled(ID, bob);
        vm.prank(bob);
        dvp.cancel(ID);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Cancelled));
    }

    function test_cancel_revertsForNonPartyIncludingOperator() public {
        _propose(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotParty.selector, ID, operator));
        dvp.cancel(ID);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotParty.selector, ID, stranger));
        dvp.cancel(ID);
    }

    function test_cancel_revertsWhenAlreadyFinal() public {
        _proposeAndAffirm(ID);
        dvp.settle(ID);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.cancel(ID);

        bytes32 id2 = keccak256("trade-2");
        _propose(id2);
        vm.startPrank(alice);
        dvp.cancel(id2);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, id2, DvP.State.Cancelled));
        dvp.cancel(id2);
        vm.stopPrank();
    }

    // --- expire and stateOf -------------------------------------------------------------------

    function test_expire_marksExpiredAfterExpiry() public {
        _proposeAndAffirm(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.NotYetExpired.selector, ID, expiry));
        dvp.expire(ID);

        vm.warp(expiry);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Expired), "effective state, before expire()");
        assertEq(uint8(dvp.getInstruction(ID).state), uint8(DvP.State.Affirmed), "stored state");

        vm.expectEmit(address(dvp));
        emit DvP.InstructionExpired(ID);
        vm.prank(stranger);
        dvp.expire(ID);
        assertEq(uint8(dvp.getInstruction(ID).state), uint8(DvP.State.Expired));

        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Expired));
        dvp.expire(ID);
    }

    function test_expire_revertsForFinalOrUnknownInstruction() public {
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.None));
        dvp.expire(ID);

        _proposeAndAffirm(ID);
        dvp.settle(ID);
        vm.warp(expiry + 1);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.expire(ID);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Settled), "a settled instruction never expires");
    }

    function test_stateOf_unknownIsNone() public view {
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.None));
    }

    // --- fuzz ---------------------------------------------------------------------------------

    function testFuzz_settle_movesExactAmounts(uint256 bondAmount, uint256 cashAmount) public {
        bondAmount = bound(bondAmount, 1, ALICE_BONDS);
        cashAmount = bound(cashAmount, 1, BOB_CASH);
        vm.prank(operator);
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, bondAmount, cashAmount, expiry);
        vm.prank(alice);
        dvp.affirm(ID);
        vm.prank(bob);
        dvp.affirm(ID);
        dvp.settle(ID);

        assertEq(bond.balanceOf(bob), bondAmount);
        assertEq(bond.balanceOf(alice), ALICE_BONDS - bondAmount);
        assertEq(cash.balanceOf(alice), cashAmount);
        assertEq(cash.balanceOf(bob), BOB_CASH - cashAmount);
        assertEq(bond.totalSupply(), ALICE_BONDS);
        assertEq(cash.totalSupply(), BOB_CASH);
    }

    /// @dev Whatever the amounts and balances, settlement is all or nothing.
    function testFuzz_settle_isAllOrNothing(uint256 bondAmount, uint256 cashAmount) public {
        bondAmount = bound(bondAmount, 1, ALICE_BONDS * 2);
        cashAmount = bound(cashAmount, 1, BOB_CASH * 2);
        vm.prank(operator);
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, bondAmount, cashAmount, expiry);
        vm.prank(alice);
        dvp.affirm(ID);
        vm.prank(bob);
        dvp.affirm(ID);

        try dvp.settle(ID) {
            assertEq(bond.balanceOf(bob), bondAmount);
            assertEq(cash.balanceOf(alice), cashAmount);
        } catch {
            _assertNothingMoved();
            assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Affirmed));
        }
    }
}
