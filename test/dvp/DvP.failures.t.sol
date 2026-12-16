// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {DvPFixture} from "./DvPFixture.sol";
import {DvP, ITransferFrom} from "../../src/dvp/DvP.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";

/// @dev Cash token that tries to settle the same instruction again from inside the cash leg.
contract ReenteringCash {
    DvP public dvp;
    bytes32 public id;
    bytes public innerRevert;

    function arm(DvP dvp_, bytes32 id_) external {
        dvp = dvp_;
        id = id_;
    }

    function transferFrom(address, address, uint256) external returns (bool) {
        try dvp.settle(id) {}
        catch (bytes memory reason) {
            innerRevert = reason;
        }
        return true;
    }
}

/// @dev Token that reports failure by returning false instead of reverting.
contract FalseReturningToken {
    function transferFrom(address, address, uint256) external pure returns (bool) {
        return false;
    }
}

/// @dev Token whose transferFrom always succeeds and records that it was called.
contract RecordingToken {
    uint256 public calls;

    function transferFrom(address, address, uint256) external returns (bool) {
        ++calls;
        return true;
    }
}

/// @notice One named test per M4 failure case. Every settlement failure asserts three things:
///         the exact error, that neither leg moved, and that the instruction is still
///         `Affirmed` (so it can be retried, cancelled or left to expire).
contract DvPFailuresTest is DvPFixture {
    function setUp() public {
        _deployAll();
    }

    function _assertStillAffirmedAndNothingMoved() internal view {
        _assertNothingMoved();
        assertEq(uint8(dvp.getInstruction(ID).state), uint8(DvP.State.Affirmed), "state rolled back");
    }

    // -------------------------------------------------------------------------------------
    // Expiry
    // -------------------------------------------------------------------------------------

    function test_expiry_settleRevertsAtExpiry() public {
        _proposeAndAffirm(ID);
        vm.warp(expiry);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionPastExpiry.selector, ID, expiry));
        dvp.settle(ID);
        _assertNothingMoved();
    }

    function test_expiry_settleSucceedsOneSecondBeforeExpiry() public {
        _proposeAndAffirm(ID);
        vm.warp(expiry - 1);
        dvp.settle(ID);
        _assertSettledOnce();
    }

    function test_expiry_affirmRevertsAtExpiry() public {
        _propose(ID);
        vm.warp(expiry);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionPastExpiry.selector, ID, expiry));
        dvp.affirm(ID);
    }

    function test_expiry_settleRevertsOnceMarkedExpired() public {
        _proposeAndAffirm(ID);
        vm.warp(expiry + 1);
        dvp.expire(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Expired));
        dvp.settle(ID);
        _assertNothingMoved();
    }

    /// @dev Time cannot be undone on a real chain, but the stored state must not depend on
    ///      that: once marked expired, the instruction stays dead.
    function test_expiry_markedExpiredIsFinalEvenIfClockWentBack() public {
        _proposeAndAffirm(ID);
        vm.warp(expiry);
        dvp.expire(ID);
        vm.warp(expiry - 1 hours);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Expired));
        dvp.settle(ID);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Expired));
        dvp.cancel(ID);
    }

    // -------------------------------------------------------------------------------------
    // Insufficient cash (and the mirror cases on the bond leg)
    // -------------------------------------------------------------------------------------

    /// @dev The bond leg runs first and succeeds, then the cash leg fails. The revert must
    ///      undo the bond leg: this is the atomicity test.
    function test_insufficientCash_settleRevertsAndBondLegIsRolledBack() public {
        _proposeAndAffirm(ID);
        vm.prank(issuer);
        cash.burn(bob, BOB_CASH - CASH_AMOUNT + 1); // one penny short

        bytes memory inner =
            abi.encodeWithSelector(TokenisedDeposit.InsufficientBalance.selector, bob, CASH_AMOUNT - 1, CASH_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(DvP.CashLegFailed.selector, ID, inner));
        dvp.settle(ID);

        assertEq(bond.balanceOf(alice), ALICE_BONDS, "bond leg rolled back");
        assertEq(bond.balanceOf(bob), 0, "buyer got no bonds without paying");
        assertEq(cash.balanceOf(alice), 0);
        assertEq(uint8(dvp.getInstruction(ID).state), uint8(DvP.State.Affirmed));
    }

    function test_insufficientCash_settleSucceedsAfterBuyerIsFunded() public {
        _proposeAndAffirm(ID);
        vm.prank(issuer);
        cash.burn(bob, BOB_CASH);
        vm.expectRevert();
        dvp.settle(ID);

        vm.prank(issuer);
        cash.mint(bob, BOB_CASH);
        dvp.settle(ID);
        _assertSettledOnce();
    }

    function test_insufficientCashAllowance_settleReverts() public {
        _proposeAndAffirm(ID);
        vm.prank(bob);
        cash.approve(address(dvp), CASH_AMOUNT - 1);

        bytes memory inner = abi.encodeWithSelector(
            TokenisedDeposit.InsufficientAllowance.selector, address(dvp), CASH_AMOUNT - 1, CASH_AMOUNT
        );
        vm.expectRevert(abi.encodeWithSelector(DvP.CashLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_insufficientBonds_settleReverts() public {
        _proposeAndAffirm(ID);
        vm.prank(tokenAgent);
        bond.burn(alice, ALICE_BONDS - BOND_AMOUNT + 1);

        bytes memory inner =
            abi.encodeWithSelector(BondToken.InsufficientBalance.selector, alice, BOND_AMOUNT - 1, BOND_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        assertEq(cash.balanceOf(bob), BOB_CASH, "buyer paid nothing");
        assertEq(uint8(dvp.getInstruction(ID).state), uint8(DvP.State.Affirmed));
    }

    function test_insufficientBondAllowance_settleReverts() public {
        _proposeAndAffirm(ID);
        vm.prank(alice);
        bond.approve(address(dvp), 0);

        bytes memory inner =
            abi.encodeWithSelector(BondToken.InsufficientAllowance.selector, address(dvp), 0, BOND_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    // -------------------------------------------------------------------------------------
    // Investor fails compliance at settlement time
    // -------------------------------------------------------------------------------------

    /// @dev The buyer was verified when the trade was affirmed; the verification lapses
    ///      before settlement.
    function test_complianceAtSettlement_buyerVerificationExpired() public {
        vm.prank(kycAgent);
        registry.updateExpiry(bob, uint64(block.timestamp + 1 hours));
        _proposeAndAffirm(ID);
        vm.warp(block.timestamp + 1 hours);

        bytes memory inner = abi.encodeWithSelector(BondToken.NotVerified.selector, bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_buyerIdentityRemoved() public {
        _proposeAndAffirm(ID);
        vm.prank(kycAgent);
        registry.deleteIdentity(bob);

        bytes memory inner = abi.encodeWithSelector(BondToken.NotVerified.selector, bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_buyerCountryBlocked() public {
        _proposeAndAffirm(ID);
        vm.prank(governance);
        compliance.setCountryBlocked(GB, true);

        bytes memory inner = abi.encodeWithSelector(BondToken.ComplianceRejected.selector, alice, bob, BOND_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_buyerWouldExceedHoldingLimit() public {
        _proposeAndAffirm(ID);
        vm.prank(governance);
        compliance.setMaxBalance(BOND_AMOUNT - 1);

        bytes memory inner = abi.encodeWithSelector(BondToken.ComplianceRejected.selector, alice, bob, BOND_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_sellerOrBuyerWalletFrozen() public {
        _proposeAndAffirm(ID);
        vm.prank(tokenAgent);
        bond.setAddressFrozen(alice, true);
        bytes memory inner = abi.encodeWithSelector(BondToken.WalletFrozen.selector, alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);

        vm.startPrank(tokenAgent);
        bond.setAddressFrozen(alice, false);
        bond.setAddressFrozen(bob, true);
        vm.stopPrank();
        inner = abi.encodeWithSelector(BondToken.WalletFrozen.selector, bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_bondPaused() public {
        _proposeAndAffirm(ID);
        vm.prank(tokenAgent);
        bond.pause();
        bytes memory inner = abi.encodeWithSelector(BondToken.TokenPaused.selector);
        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    /// @dev Cash-side compliance: the seller is no longer an approved bank customer, so she
    ///      cannot be paid. The bond leg, which already ran, is rolled back.
    function test_complianceAtSettlement_sellerRemovedFromCashAllowlist() public {
        _proposeAndAffirm(ID);
        vm.prank(issuer);
        cash.setAllowed(alice, false);

        bytes memory inner = abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.CashLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_buyerRemovedFromCashAllowlist() public {
        _proposeAndAffirm(ID);
        vm.prank(issuer);
        cash.setAllowed(bob, false);

        bytes memory inner = abi.encodeWithSelector(TokenisedDeposit.NotAllowed.selector, bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.CashLegFailed.selector, ID, inner));
        dvp.settle(ID);
        _assertStillAffirmedAndNothingMoved();
    }

    function test_complianceAtSettlement_settleSucceedsAfterVerificationRenewed() public {
        _proposeAndAffirm(ID);
        vm.prank(kycAgent);
        registry.deleteIdentity(bob);
        vm.expectRevert();
        dvp.settle(ID);

        vm.prank(kycAgent);
        registry.registerIdentity(bob, GB, kycExpiry);
        dvp.settle(ID);
        _assertSettledOnce();
    }

    // -------------------------------------------------------------------------------------
    // Double settlement
    // -------------------------------------------------------------------------------------

    function test_doubleSettlement_secondAttemptReverts() public {
        _proposeAndAffirm(ID);
        dvp.settle(ID);

        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.settle(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.settle(ID);

        _assertSettledOnce();
    }

    function test_doubleSettlement_sameIdCannotBeProposedAgain() public {
        _proposeAndAffirm(ID);
        dvp.settle(ID);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.InstructionExists.selector, ID));
        dvp.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        _assertSettledOnce();
    }

    function test_doubleSettlement_affirmAfterSettlementReverts() public {
        _proposeAndAffirm(ID);
        dvp.settle(ID);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.affirm(ID);
    }

    /// @dev A cash token that calls settle again from inside the cash leg. The inner call
    ///      must fail with WrongState(Settled), because the state is written before the
    ///      token calls. The bond therefore moves exactly once.
    function test_doubleSettlement_reentrantSettleFromTokenReverts() public {
        ReenteringCash evil = new ReenteringCash();
        DvP dvp2 = new DvP(governance, ITransferFrom(address(bond)), ITransferFrom(address(evil)));
        evil.arm(dvp2, ID);
        vm.prank(alice);
        bond.approve(address(dvp2), type(uint256).max);

        vm.prank(alice);
        dvp2.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.prank(alice);
        dvp2.affirm(ID);
        vm.prank(bob);
        dvp2.affirm(ID);
        dvp2.settle(ID);

        assertEq(
            evil.innerRevert(),
            abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled),
            "re-entrant settle must be rejected"
        );
        assertEq(bond.balanceOf(bob), BOND_AMOUNT, "bond moved exactly once");
    }

    // -------------------------------------------------------------------------------------
    // A party cancelling after affirming
    // -------------------------------------------------------------------------------------

    function test_cancelAfterAffirming_sellerCancelsAfterBothAffirmed() public {
        _proposeAndAffirm(ID);
        vm.expectEmit(address(dvp));
        emit DvP.InstructionCancelled(ID, alice);
        vm.prank(alice);
        dvp.cancel(ID);

        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Cancelled));
        dvp.settle(ID);
        _assertNothingMoved();
    }

    function test_cancelAfterAffirming_buyerCancelsAfterBothAffirmed() public {
        _proposeAndAffirm(ID);
        vm.prank(bob);
        dvp.cancel(ID);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Cancelled));
        dvp.settle(ID);
        _assertNothingMoved();
    }

    function test_cancelAfterAffirming_onlyOneSideAffirmedThenCancels() public {
        _propose(ID);
        vm.startPrank(alice);
        dvp.affirm(ID);
        dvp.cancel(ID);
        vm.stopPrank();

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Cancelled));
        dvp.affirm(ID);
    }

    function test_cancelAfterAffirming_cancelledIsFinal() public {
        _proposeAndAffirm(ID);
        vm.prank(alice);
        dvp.cancel(ID);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Cancelled));
        dvp.affirm(ID);
        vm.warp(expiry);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Cancelled));
        dvp.expire(ID);
        assertEq(uint8(dvp.stateOf(ID)), uint8(DvP.State.Cancelled), "cancelled never turns into expired");
    }

    /// @dev Settlement and cancellation race: whichever transaction is mined first wins, and
    ///      the loser reverts.
    function test_cancelAfterAffirming_cancelAfterSettlementReverts() public {
        _proposeAndAffirm(ID);
        dvp.settle(ID);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID, DvP.State.Settled));
        dvp.cancel(ID);
        _assertSettledOnce();
    }

    // -------------------------------------------------------------------------------------
    // Tokens that misbehave
    // -------------------------------------------------------------------------------------

    function test_tokenReturnsFalse_bondLeg() public {
        FalseReturningToken bad = new FalseReturningToken();
        DvP dvp2 = new DvP(governance, ITransferFrom(address(bad)), ITransferFrom(address(cash)));
        vm.prank(alice);
        dvp2.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.prank(alice);
        dvp2.affirm(ID);
        vm.prank(bob);
        dvp2.affirm(ID);

        vm.expectRevert(abi.encodeWithSelector(DvP.BondLegFailed.selector, ID, bytes("")));
        dvp2.settle(ID);
    }

    /// @dev The bond leg succeeds on a recording token; the cash leg returns false. The
    ///      recording token's counter must be back at zero, proving the first leg was undone.
    function test_tokenReturnsFalse_cashLegRollsBackBondLeg() public {
        RecordingToken good = new RecordingToken();
        FalseReturningToken bad = new FalseReturningToken();
        DvP dvp2 = new DvP(governance, ITransferFrom(address(good)), ITransferFrom(address(bad)));
        vm.prank(alice);
        dvp2.propose(ID, _so(ID), _bo(ID), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
        vm.prank(alice);
        dvp2.affirm(ID);
        vm.prank(bob);
        dvp2.affirm(ID);

        vm.expectRevert(abi.encodeWithSelector(DvP.CashLegFailed.selector, ID, bytes("")));
        dvp2.settle(ID);
        assertEq(good.calls(), 0, "first leg rolled back");
        assertEq(uint8(dvp2.getInstruction(ID).state), uint8(DvP.State.Affirmed));
    }

    // --- an order used twice ------------------------------------------------------------------
    // The settlement service re-matching an order (after its orders file was reordered or
    // edited) produces a new instruction id. The order ids are what stop a second fill.

    bytes32 internal constant ID2 = keccak256("re-matched trade");
    bytes32 internal constant SELL_ORDER = keccak256("sell order");
    bytes32 internal constant BUY_ORDER = keccak256("buy order");
    bytes32 internal constant OTHER_ORDER = keccak256("another order");

    function _proposeWithOrders(bytes32 id, bytes32 sellOrder, bytes32 buyOrder) internal {
        vm.prank(operator);
        dvp.propose(id, sellOrder, buyOrder, alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
    }

    function test_orderReuse_sellOrderCannotBackASecondInstruction() public {
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);

        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, SELL_ORDER, ID));
        _proposeWithOrders(ID2, SELL_ORDER, OTHER_ORDER);
        assertEq(uint8(dvp.stateOf(ID2)), uint8(DvP.State.None));
        assertEq(dvp.instructionOfOrder(OTHER_ORDER), bytes32(0), "the fresh order was not consumed by the failed call");
    }

    function test_orderReuse_buyOrderCannotBackASecondInstruction() public {
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);

        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, BUY_ORDER, ID));
        _proposeWithOrders(ID2, OTHER_ORDER, BUY_ORDER);
        assertEq(dvp.instructionOfOrder(OTHER_ORDER), bytes32(0));
    }

    function test_orderReuse_rejectedAfterSettlement() public {
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);
        vm.prank(alice);
        dvp.affirm(ID);
        vm.prank(bob);
        dvp.affirm(ID);
        dvp.settle(ID);
        uint256 aliceBonds = bond.balanceOf(alice);
        uint256 bobCash = cash.balanceOf(bob);

        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, SELL_ORDER, ID));
        _proposeWithOrders(ID2, SELL_ORDER, OTHER_ORDER);
        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, BUY_ORDER, ID));
        _proposeWithOrders(ID2, OTHER_ORDER, BUY_ORDER);

        // With no second instruction there is nothing to affirm or settle.
        vm.expectRevert(abi.encodeWithSelector(DvP.WrongState.selector, ID2, DvP.State.None));
        dvp.settle(ID2);
        assertEq(bond.balanceOf(alice), aliceBonds);
        assertEq(cash.balanceOf(bob), bobCash);
    }

    function test_orderReuse_rejectedAfterCancel() public {
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);
        vm.prank(bob);
        dvp.cancel(ID);

        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, SELL_ORDER, ID));
        _proposeWithOrders(ID2, SELL_ORDER, OTHER_ORDER);
        assertEq(dvp.instructionOfOrder(SELL_ORDER), ID, "a cancelled instruction still holds its orders");
    }

    function test_orderReuse_rejectedAfterExpiry() public {
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);
        vm.warp(expiry);
        dvp.expire(ID);
        uint64 later = uint64(block.timestamp + 1 days);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, BUY_ORDER, ID));
        dvp.propose(ID2, OTHER_ORDER, BUY_ORDER, alice, bob, BOND_AMOUNT, CASH_AMOUNT, later);
    }

    function test_orderReuse_sameOrderOnBothSidesRejected() public {
        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, SELL_ORDER, ID));
        _proposeWithOrders(ID, SELL_ORDER, SELL_ORDER);
        assertEq(dvp.instructionOfOrder(SELL_ORDER), bytes32(0));
    }

    function test_orderReuse_zeroOrderIdRejected() public {
        vm.expectRevert(DvP.ZeroOrderId.selector);
        _proposeWithOrders(ID, bytes32(0), BUY_ORDER);
        vm.expectRevert(DvP.ZeroOrderId.selector);
        _proposeWithOrders(ID, SELL_ORDER, bytes32(0));
    }

    function test_orderReuse_recordsAndAnnouncesTheOrders() public {
        vm.expectEmit(true, true, true, true, address(dvp));
        emit DvP.OrdersConsumed(ID, SELL_ORDER, BUY_ORDER);
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);
        assertEq(dvp.instructionOfOrder(SELL_ORDER), ID);
        assertEq(dvp.instructionOfOrder(BUY_ORDER), ID);
    }

    function testFuzz_orderReuse_noSecondInstructionForEitherOrder(bytes32 id2, bytes32 fresh, bool reuseSell) public {
        vm.assume(id2 != ID && fresh != bytes32(0) && fresh != SELL_ORDER && fresh != BUY_ORDER);
        _proposeWithOrders(ID, SELL_ORDER, BUY_ORDER);

        bytes32 spent = reuseSell ? SELL_ORDER : BUY_ORDER;
        vm.expectRevert(abi.encodeWithSelector(DvP.OrderAlreadyUsed.selector, spent, ID));
        if (reuseSell) _proposeWithOrders(id2, SELL_ORDER, fresh);
        else _proposeWithOrders(id2, fresh, BUY_ORDER);
    }
}
