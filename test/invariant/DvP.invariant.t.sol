// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DvPFixture} from "../dvp/DvPFixture.sol";
import {DvP} from "../../src/dvp/DvP.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";

/// @notice Random instruction lifecycles between three parties, with disturbances that make
///         settlement fail (lost KYC, frozen wallets, allowlist removal, reduced allowances,
///         time passing).
/// @dev The handler never transfers, mints or burns directly, so the only way a balance can
///      change is a settlement. It keeps its own ledger of what each settled instruction
///      should have moved; the invariants compare the real balances with that ledger.
contract DvPHandler is Test {
    DvP internal dvp;
    BondToken internal bond;
    TokenisedDeposit internal cash;
    IdentityRegistry internal registry;
    address internal operator;
    address internal kycAgent;
    address internal tokenAgent;
    address internal issuer;

    address[] public parties;
    bytes32[] public ids;

    mapping(address => int256) public expectedBondDelta;
    mapping(address => int256) public expectedCashDelta;
    mapping(bytes32 => uint256) public settleCount;
    mapping(bytes32 => DvP.State) public lastState;

    /// @dev Order ids the random `propose` draws from. A small pool, so the same order is
    ///      offered to several instructions and the single-use rule is actually exercised.
    bytes32[] public orders;
    /// @dev The first instruction each order was accepted for, as seen by this handler.
    mapping(bytes32 => bytes32) public orderOwner;
    bool public orderBackedTwoInstructions;
    uint256 public orderReuseRejections;

    bool public settledPastExpiry;
    bool public settledWithoutBothAffirmations;
    bool public illegalTransition;
    uint256 public settlements;
    uint256 public failedSettlements;

    constructor(
        DvP dvp_,
        BondToken bond_,
        TokenisedDeposit cash_,
        IdentityRegistry registry_,
        address[4] memory roles, // operator, kycAgent, tokenAgent, issuer
        address[] memory parties_
    ) {
        dvp = dvp_;
        bond = bond_;
        cash = cash_;
        registry = registry_;
        operator = roles[0];
        kycAgent = roles[1];
        tokenAgent = roles[2];
        issuer = roles[3];
        parties = parties_;
        for (uint256 i = 0; i < 12; ++i) {
            ids.push(keccak256(abi.encode("trade", i)));
        }
        for (uint256 i = 0; i < 20; ++i) {
            orders.push(keccak256(abi.encode("order", i)));
        }
    }

    function orderCount() external view returns (uint256) {
        return orders.length;
    }

    /// @dev Records that `id` was accepted with these two orders; flags any order that had
    ///      already been accepted for another instruction.
    function _recordOrders(bytes32 id, bytes32 sellOrder, bytes32 buyOrder) internal {
        if (orderOwner[sellOrder] != bytes32(0) || orderOwner[buyOrder] != bytes32(0) || sellOrder == buyOrder) {
            orderBackedTwoInstructions = true;
        }
        orderOwner[sellOrder] = id;
        orderOwner[buyOrder] = id;
    }

    function partyCount() external view returns (uint256) {
        return parties.length;
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function _p(uint256 seed) internal view returns (address) {
        return parties[bound(seed, 0, parties.length - 1)];
    }

    function _id(uint256 seed) internal view returns (bytes32) {
        return ids[bound(seed, 0, ids.length - 1)];
    }

    /// @dev After every action, check each instruction only moved along a legal edge of the
    ///      state machine, and that final states never change.
    modifier checkTransitions() {
        _;
        _sync();
    }

    function _sync() internal {
        for (uint256 i = 0; i < ids.length; ++i) {
            DvP.State old = lastState[ids[i]];
            DvP.State now_ = dvp.getInstruction(ids[i]).state;
            if (old == now_) continue;
            bool legal = (old == DvP.State.None && now_ == DvP.State.Proposed)
                || (old == DvP.State.Proposed
                    && (now_ == DvP.State.Affirmed || now_ == DvP.State.Cancelled || now_ == DvP.State.Expired))
                || (old == DvP.State.Affirmed
                    && (now_ == DvP.State.Settled || now_ == DvP.State.Cancelled || now_ == DvP.State.Expired));
            if (!legal) illegalTransition = true;
            lastState[ids[i]] = now_;
        }
    }

    // --- lifecycle ----------------------------------------------------------------------------

    function propose(
        uint256 idSeed,
        uint256 orderSeed,
        uint256 s,
        uint256 b,
        uint256 bondAmt,
        uint256 cashAmt,
        uint256 life
    ) external checkTransitions {
        bytes32 id = _id(idSeed);
        // Hashed so the two picks are spread over the pool and independent of each other.
        bytes32 sellOrder = orders[uint256(keccak256(abi.encode(orderSeed, "sell"))) % orders.length];
        bytes32 buyOrder = orders[uint256(keccak256(abi.encode(orderSeed, "buy"))) % orders.length];
        bool idFree = dvp.getInstruction(id).state == DvP.State.None;
        bool orderSpent = orderOwner[sellOrder] != bytes32(0) || orderOwner[buyOrder] != bytes32(0);
        vm.prank(operator);
        try dvp.propose(
            id,
            sellOrder,
            buyOrder,
            _p(s),
            _p(b),
            bound(bondAmt, 0, 40),
            bound(cashAmt, 0, 20_000_00),
            uint64(block.timestamp + bound(life, 0, 3 days))
        ) {
            _recordOrders(id, sellOrder, buyOrder);
        } catch {
            if (idFree && orderSpent) ++orderReuseRejections;
        }
    }

    function affirm(uint256 idSeed, uint256 who) external checkTransitions {
        vm.prank(_p(who));
        try dvp.affirm(_id(idSeed)) {} catch {}
    }

    /// @dev Affirms with the actual seller and buyer, so instructions reach `Affirmed` often.
    function affirmBoth(uint256 idSeed) external checkTransitions {
        bytes32 id = _id(idSeed);
        DvP.Instruction memory ins = dvp.getInstruction(id);
        vm.prank(ins.seller);
        try dvp.affirm(id) {} catch {}
        vm.prank(ins.buyer);
        try dvp.affirm(id) {} catch {}
    }

    function settle(uint256 idSeed, address caller) external checkTransitions {
        bytes32 id = _id(idSeed);
        DvP.Instruction memory ins = dvp.getInstruction(id);
        vm.prank(caller);
        try dvp.settle(id) {
            ++settlements;
            ++settleCount[id];
            if (block.timestamp >= ins.expiry) settledPastExpiry = true;
            if (!ins.sellerAffirmed || !ins.buyerAffirmed) settledWithoutBothAffirmations = true;
            expectedBondDelta[ins.seller] -= int256(ins.bondAmount);
            expectedBondDelta[ins.buyer] += int256(ins.bondAmount);
            expectedCashDelta[ins.buyer] -= int256(ins.cashAmount);
            expectedCashDelta[ins.seller] += int256(ins.cashAmount);
        } catch {
            ++failedSettlements;
        }
    }

    /// @dev A whole trade in one action, on a fresh id: propose, both affirm, then try to
    ///      settle. Disturbances left behind by earlier actions decide whether it settles.
    ///      Without this, random sequences seldom line up all four steps.
    function tradeThrough(uint256 s, uint256 b, uint256 bondAmt, uint256 cashAmt, address caller)
        external
        checkTransitions
    {
        if (ids.length >= 48) return;
        address seller = _p(s);
        address buyer = _p(b);
        if (seller == buyer) return;
        bytes32 id = keccak256(abi.encode("through", ids.length));
        ids.push(id);
        vm.prank(operator);
        bytes32 sellOrder = keccak256(abi.encode(id, "sell"));
        bytes32 buyOrder = keccak256(abi.encode(id, "buy"));
        dvp.propose(
            id,
            sellOrder,
            buyOrder,
            seller,
            buyer,
            bound(bondAmt, 1, 40),
            bound(cashAmt, 1, 20_000_00),
            uint64(block.timestamp + 1 days)
        );
        _recordOrders(id, sellOrder, buyOrder);
        _sync();
        vm.prank(seller);
        dvp.affirm(id);
        vm.prank(buyer);
        dvp.affirm(id);
        _sync();
        this.settle(ids.length - 1, caller);
    }

    function cancel(uint256 idSeed, uint256 who) external checkTransitions {
        vm.prank(_p(who));
        try dvp.cancel(_id(idSeed)) {} catch {}
    }

    function expire(uint256 idSeed) external checkTransitions {
        try dvp.expire(_id(idSeed)) {} catch {}
    }

    // --- disturbances -------------------------------------------------------------------------

    function warp(uint256 by) external checkTransitions {
        vm.warp(block.timestamp + bound(by, 1, 12 hours));
    }

    // Each disturbance breaks things one time in four and repairs them otherwise, so the
    // system is healthy often enough for settlements to succeed between failures.

    /// @dev Hashed first: the fuzzer favours edge values such as 0 and 1, and a plain
    ///      `roll % 4` would make "break" far more common than one in four.
    function _breaks(uint256 roll) internal pure returns (bool) {
        return uint256(keccak256(abi.encode(roll))) % 4 == 0;
    }

    function setKyc(uint256 who, uint256 roll) external checkTransitions {
        address p = _p(who);
        vm.startPrank(kycAgent);
        if (!_breaks(roll)) {
            try registry.registerIdentity(p, 826, uint64(block.timestamp + 30 days)) {}
            catch {
                registry.updateExpiry(p, uint64(block.timestamp + 30 days));
            }
        } else {
            try registry.deleteIdentity(p) {} catch {}
        }
        vm.stopPrank();
    }

    function setFrozen(uint256 who, uint256 roll) external checkTransitions {
        vm.prank(tokenAgent);
        bond.setAddressFrozen(_p(who), _breaks(roll));
    }

    function setCashAllowed(uint256 who, uint256 roll) external checkTransitions {
        vm.prank(issuer);
        cash.setAllowed(_p(who), !_breaks(roll));
    }

    function setAllowances(uint256 who, uint256 roll, uint256 bondAllowance, uint256 cashAllowance)
        external
        checkTransitions
    {
        address p = _p(who);
        bool full = !_breaks(roll);
        vm.startPrank(p);
        bond.approve(address(dvp), full ? type(uint256).max : bound(bondAllowance, 0, 80));
        cash.approve(address(dvp), full ? type(uint256).max : bound(cashAllowance, 0, 40_000_00));
        vm.stopPrank();
    }
}

contract DvPInvariantTest is DvPFixture {
    DvPHandler internal handler;
    address[] internal parties;
    mapping(address => uint256) internal initialBond;
    mapping(address => uint256) internal initialCash;
    uint256 internal initialBondSupply;
    uint256 internal initialCashSupply;

    function setUp() public {
        _deployAll();
        address carol = makeAddr("carol");
        parties.push(alice);
        parties.push(bob);
        parties.push(carol);

        // Give every party an identity, bank approval, both assets and both allowances, so
        // any of them can be seller or buyer.
        vm.prank(kycAgent);
        registry.registerIdentity(carol, GB, kycExpiry);
        vm.prank(issuer);
        cash.setAllowed(carol, true);
        for (uint256 i = 0; i < parties.length; ++i) {
            vm.prank(tokenAgent);
            bond.mint(parties[i], 100);
            vm.prank(issuer);
            cash.mint(parties[i], 50_000_00);
            vm.startPrank(parties[i]);
            bond.approve(address(dvp), type(uint256).max);
            cash.approve(address(dvp), type(uint256).max);
            vm.stopPrank();
            initialBond[parties[i]] = bond.balanceOf(parties[i]);
            initialCash[parties[i]] = cash.balanceOf(parties[i]);
        }

        initialBondSupply = bond.totalSupply();
        initialCashSupply = cash.totalSupply();

        handler = new DvPHandler(dvp, bond, cash, registry, [operator, kycAgent, tokenAgent, issuer], parties);
        targetContract(address(handler));
    }

    /// @dev The atomicity invariant. Each party's real bond and cash balances equal their
    ///      starting balances plus exactly what the settled instructions say. If a bond leg
    ///      ever moved without its cash leg (or the reverse), or anything moved without a
    ///      successful settle, one of these comparisons fails.
    function invariant_bothLegsMoveTogetherOrNotAtAll() public view {
        for (uint256 i = 0; i < parties.length; ++i) {
            address p = parties[i];
            assertEq(int256(bond.balanceOf(p)), int256(initialBond[p]) + handler.expectedBondDelta(p), "bond ledger");
            assertEq(int256(cash.balanceOf(p)), int256(initialCash[p]) + handler.expectedCashDelta(p), "cash ledger");
        }
    }

    function invariant_supplyConservedAndDvpHoldsNothing() public view {
        uint256 bondSum;
        uint256 cashSum;
        for (uint256 i = 0; i < parties.length; ++i) {
            bondSum += bond.balanceOf(parties[i]);
            cashSum += cash.balanceOf(parties[i]);
        }
        assertEq(bondSum, bond.totalSupply(), "bond supply");
        assertEq(cashSum, cash.totalSupply(), "cash supply");
        assertEq(bond.totalSupply(), initialBondSupply, "bond supply changed");
        assertEq(cash.totalSupply(), initialCashSupply, "cash supply changed");
        assertEq(bond.balanceOf(address(dvp)), 0);
        assertEq(cash.balanceOf(address(dvp)), 0);
    }

    function invariant_expiredInstructionNeverSettles() public view {
        assertFalse(handler.settledPastExpiry(), "an instruction settled at or after its expiry");
    }

    function invariant_noInstructionSettlesTwiceOrWithoutBothAffirmations() public view {
        assertFalse(handler.settledWithoutBothAffirmations(), "settled without both affirmations");
        uint256 n = handler.idCount();
        for (uint256 i = 0; i < n; ++i) {
            bytes32 id = handler.ids(i);
            uint256 count = handler.settleCount(id);
            assertLe(count, 1, "settled twice");
            assertEq(count == 1, dvp.getInstruction(id).state == DvP.State.Settled, "Settled state vs settle count");
        }
    }

    function invariant_stateMachineOnlyMovesForwardAndFinalStatesStay() public view {
        assertFalse(handler.illegalTransition(), "illegal state transition");
    }

    /// @dev An order backs at most one instruction, ever, and the contract's record of which
    ///      one never changes, whatever happens to that instruction afterwards.
    function invariant_noOrderBacksTwoInstructions() public view {
        assertFalse(handler.orderBackedTwoInstructions(), "an order was accepted for a second instruction");
        uint256 n = handler.orderCount();
        for (uint256 i = 0; i < n; ++i) {
            bytes32 order = handler.orders(i);
            assertEq(dvp.instructionOfOrder(order), handler.orderOwner(order), "order record changed");
        }
    }

    /// @dev Not a property of the contract: reports how much of the campaign actually settled,
    ///      so a handler that never reaches settlement is noticed.
    function afterInvariant() public {
        emit log_named_uint("settlements", handler.settlements());
        emit log_named_uint("failed settle attempts", handler.failedSettlements());
        emit log_named_uint("proposals rejected for a spent order", handler.orderReuseRejections());
    }
}
