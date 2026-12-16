// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DvPFixture} from "../dvp/DvPFixture.sol";
import {DvP} from "../../src/dvp/DvP.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {Compliance} from "../../src/bond/Compliance.sol";

/// @notice Everything at once: DvP lifecycles, direct transfers of both tokens, mints, burns,
///         forced transfers, KYC changes, freezes, pauses, allowlist changes, compliance rule
///         changes and time passing, over four parties.
/// @dev Unlike DvPHandler, balances here change for many reasons, so atomicity is checked per
///      settle call: balances are snapshotted around the call and compared with the
///      instruction's amounts.
contract SystemHandler is Test {
    DvP internal dvp;
    BondToken internal bond;
    TokenisedDeposit internal cash;
    IdentityRegistry internal registry;
    Compliance internal compliance;
    address internal governance;
    address internal operator;
    address internal kycAgent;
    address internal tokenAgent;
    address internal issuer;

    address[] public parties;
    bytes32[] public ids;

    // Supply ledgers: the only legitimate sources of supply change.
    uint256 public bondMinted;
    uint256 public bondBurned;
    uint256 public cashMinted;
    uint256 public cashBurned;

    // Violations.
    bool public oneLegMoved; // a successful settle did not move exactly both legs
    bool public failedSettleMovedSomething; // a reverted settle changed a balance
    bool public bystanderChanged; // a settle changed a balance of a non-party
    bool public settledPastExpiry;
    bool public settledTwice;
    bool public supplyChangedBySettle;

    mapping(bytes32 => bool) public hasSettled;
    uint256 public settlements;
    uint256 public failedSettlements;

    struct Roles {
        address governance;
        address operator;
        address kycAgent;
        address tokenAgent;
        address issuer;
    }

    constructor(
        DvP dvp_,
        BondToken bond_,
        TokenisedDeposit cash_,
        IdentityRegistry registry_,
        Compliance compliance_,
        Roles memory roles,
        address[] memory parties_,
        uint256 bondMinted_,
        uint256 cashMinted_
    ) {
        dvp = dvp_;
        bond = bond_;
        cash = cash_;
        registry = registry_;
        compliance = compliance_;
        governance = roles.governance;
        operator = roles.operator;
        kycAgent = roles.kycAgent;
        tokenAgent = roles.tokenAgent;
        issuer = roles.issuer;
        parties = parties_;
        bondMinted = bondMinted_;
        cashMinted = cashMinted_;
    }

    function partyCount() external view returns (uint256) {
        return parties.length;
    }

    function _p(uint256 seed) internal view returns (address) {
        return parties[bound(seed, 0, parties.length - 1)];
    }

    /// @dev One in four: see DvPHandler._breaks for why the roll is hashed.
    function _breaks(uint256 roll) internal pure returns (bool) {
        return uint256(keccak256(abi.encode(roll))) % 4 == 0;
    }

    function _snapshot() internal view returns (uint256[] memory b, uint256[] memory c) {
        uint256 n = parties.length;
        b = new uint256[](n);
        c = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            b[i] = bond.balanceOf(parties[i]);
            c[i] = cash.balanceOf(parties[i]);
        }
    }

    // --- DvP ----------------------------------------------------------------------------------

    function propose(uint256 s, uint256 b, uint256 bondAmt, uint256 cashAmt, uint256 life) external {
        if (ids.length >= 40) return;
        bytes32 id = keccak256(abi.encode("trade", ids.length));
        vm.prank(operator);
        try dvp.propose(
            id,
            keccak256(abi.encode(id, "sell")),
            keccak256(abi.encode(id, "buy")),
            _p(s),
            _p(b),
            bound(bondAmt, 1, 40),
            bound(cashAmt, 1, 20_000_00),
            uint64(block.timestamp + bound(life, 1, 2 days))
        ) {
            ids.push(id);
        } catch {}
    }

    function affirmBoth(uint256 idSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[bound(idSeed, 0, ids.length - 1)];
        DvP.Instruction memory ins = dvp.getInstruction(id);
        vm.prank(ins.seller);
        try dvp.affirm(id) {} catch {}
        vm.prank(ins.buyer);
        try dvp.affirm(id) {} catch {}
    }

    function cancel(uint256 idSeed, bool bySeller) external {
        if (ids.length == 0) return;
        bytes32 id = ids[bound(idSeed, 0, ids.length - 1)];
        DvP.Instruction memory ins = dvp.getInstruction(id);
        vm.prank(bySeller ? ins.seller : ins.buyer);
        try dvp.cancel(id) {} catch {}
    }

    function expire(uint256 idSeed) external {
        if (ids.length == 0) return;
        try dvp.expire(ids[bound(idSeed, 0, ids.length - 1)]) {} catch {}
    }

    /// @dev The core check. Around every settle attempt, compare all balances and supplies.
    function settle(uint256 idSeed, address caller) external {
        if (ids.length == 0) return;
        bytes32 id = ids[bound(idSeed, 0, ids.length - 1)];
        DvP.Instruction memory ins = dvp.getInstruction(id);
        (uint256[] memory b0, uint256[] memory c0) = _snapshot();
        uint256 bondSupply = bond.totalSupply();
        uint256 cashSupply = cash.totalSupply();

        vm.prank(caller);
        bool ok;
        try dvp.settle(id) {
            ok = true;
        } catch {}

        (uint256[] memory b1, uint256[] memory c1) = _snapshot();
        if (bond.totalSupply() != bondSupply || cash.totalSupply() != cashSupply) supplyChangedBySettle = true;

        if (!ok) {
            ++failedSettlements;
            for (uint256 i = 0; i < parties.length; ++i) {
                if (b1[i] != b0[i] || c1[i] != c0[i]) failedSettleMovedSomething = true;
            }
            return;
        }

        ++settlements;
        if (hasSettled[id]) settledTwice = true;
        hasSettled[id] = true;
        if (block.timestamp >= ins.expiry) settledPastExpiry = true;
        for (uint256 i = 0; i < parties.length; ++i) {
            address p = parties[i];
            if (p == ins.seller) {
                if (b0[i] - b1[i] != ins.bondAmount || c1[i] - c0[i] != ins.cashAmount) oneLegMoved = true;
            } else if (p == ins.buyer) {
                if (b1[i] - b0[i] != ins.bondAmount || c0[i] - c1[i] != ins.cashAmount) oneLegMoved = true;
            } else if (b1[i] != b0[i] || c1[i] != c0[i]) {
                bystanderChanged = true;
            }
        }
    }

    /// @dev A whole trade in one action, so settlements are common enough to be meaningful.
    function tradeThrough(uint256 s, uint256 b, uint256 bondAmt, uint256 cashAmt, address caller) external {
        if (ids.length >= 40) return;
        address seller = _p(s);
        address buyer = _p(b);
        if (seller == buyer) return;
        bytes32 id = keccak256(abi.encode("trade", ids.length));
        vm.prank(operator);
        dvp.propose(
            id,
            keccak256(abi.encode(id, "sell")),
            keccak256(abi.encode(id, "buy")),
            seller,
            buyer,
            bound(bondAmt, 1, 40),
            bound(cashAmt, 1, 20_000_00),
            uint64(block.timestamp + 1 days)
        );
        ids.push(id);
        vm.prank(seller);
        dvp.affirm(id);
        vm.prank(buyer);
        dvp.affirm(id);
        this.settle(ids.length - 1, caller);
    }

    // --- direct token activity ----------------------------------------------------------------

    function bondTransfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _p(from);
        vm.prank(f);
        try bond.transfer(_p(to), bound(amount, 0, bond.balanceOf(f))) {} catch {}
    }

    function cashTransfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _p(from);
        vm.prank(f);
        try cash.transfer(_p(to), bound(amount, 0, cash.balanceOf(f))) {} catch {}
    }

    function bondMint(uint256 to, uint256 amount) external {
        amount = bound(amount, 0, 50);
        vm.prank(tokenAgent);
        try bond.mint(_p(to), amount) {
            bondMinted += amount;
        } catch {}
    }

    function bondBurn(uint256 from, uint256 amount) external {
        address f = _p(from);
        amount = bound(amount, 0, bond.balanceOf(f) / 4);
        vm.prank(tokenAgent);
        try bond.burn(f, amount) {
            bondBurned += amount;
        } catch {}
    }

    function bondForcedTransfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _p(from);
        vm.prank(tokenAgent);
        try bond.forcedTransfer(f, _p(to), bound(amount, 0, bond.balanceOf(f) / 4)) {} catch {}
    }

    function cashMint(uint256 to, uint256 amount) external {
        amount = bound(amount, 0, 10_000_00);
        vm.prank(issuer);
        try cash.mint(_p(to), amount) {
            cashMinted += amount;
        } catch {}
    }

    function cashBurn(uint256 from, uint256 amount) external {
        address f = _p(from);
        amount = bound(amount, 0, cash.balanceOf(f) / 4);
        vm.prank(issuer);
        try cash.burn(f, amount) {
            cashBurned += amount;
        } catch {}
    }

    // --- disturbances (break one time in four, repair otherwise) ---------------------------------

    function setKyc(uint256 who, uint256 roll) external {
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

    function setFrozen(uint256 who, uint256 roll) external {
        vm.prank(tokenAgent);
        bond.setAddressFrozen(_p(who), _breaks(roll));
    }

    function setPaused(uint256 roll) external {
        vm.prank(tokenAgent);
        if (_breaks(roll)) bond.pause();
        else bond.unpause();
    }

    function setCashAllowed(uint256 who, uint256 roll) external {
        vm.prank(issuer);
        cash.setAllowed(_p(who), !_breaks(roll));
    }

    function setMaxBalance(uint256 roll, uint256 max) external {
        vm.prank(governance);
        compliance.setMaxBalance(_breaks(roll) ? bound(max, 1, 200) : 0);
    }

    function setAllowances(uint256 who, uint256 roll, uint256 bondAllowance, uint256 cashAllowance) external {
        address p = _p(who);
        bool full = !_breaks(roll);
        vm.startPrank(p);
        bond.approve(address(dvp), full ? type(uint256).max : bound(bondAllowance, 0, 80));
        cash.approve(address(dvp), full ? type(uint256).max : bound(cashAllowance, 0, 40_000_00));
        vm.stopPrank();
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 1, 8 hours));
    }
}

/// @notice M6 invariants across BondToken, TokenisedDeposit and DvP.
contract SystemInvariantTest is DvPFixture {
    SystemHandler internal handler;
    address[] internal parties;

    function setUp() public {
        _deployAll();
        parties.push(alice);
        parties.push(bob);
        parties.push(makeAddr("carol"));
        parties.push(makeAddr("dave"));

        for (uint256 i = 0; i < parties.length; ++i) {
            address p = parties[i];
            if (!registry.contains(p)) {
                vm.prank(kycAgent);
                registry.registerIdentity(p, GB, kycExpiry);
            }
            vm.startPrank(issuer);
            cash.setAllowed(p, true);
            cash.mint(p, 50_000_00);
            vm.stopPrank();
            vm.prank(tokenAgent);
            bond.mint(p, 100);
            vm.startPrank(p);
            bond.approve(address(dvp), type(uint256).max);
            cash.approve(address(dvp), type(uint256).max);
            vm.stopPrank();
        }

        handler = new SystemHandler(
            dvp,
            bond,
            cash,
            registry,
            compliance,
            SystemHandler.Roles(governance, operator, kycAgent, tokenAgent, issuer),
            parties,
            bond.totalSupply(),
            cash.totalSupply()
        );
        targetContract(address(handler));
    }

    /// @dev M6: total supply of each token is conserved. It changes only by the amounts
    ///      minted and burned, never by transfers, forced transfers or settlement.
    function invariant_bondSupplyIsConserved() public view {
        assertEq(bond.totalSupply(), handler.bondMinted() - handler.bondBurned(), "bond supply ledger");
        uint256 sum;
        for (uint256 i = 0; i < parties.length; ++i) {
            sum += bond.balanceOf(parties[i]);
        }
        assertEq(sum, bond.totalSupply(), "bond balances");
        assertFalse(handler.supplyChangedBySettle(), "a settle attempt changed a total supply");
    }

    function invariant_cashSupplyIsConserved() public view {
        assertEq(cash.totalSupply(), handler.cashMinted() - handler.cashBurned(), "cash supply ledger");
        uint256 sum;
        for (uint256 i = 0; i < parties.length; ++i) {
            sum += cash.balanceOf(parties[i]);
        }
        assertEq(sum, cash.totalSupply(), "cash balances");
    }

    /// @dev M6: no instruction ever settles one leg without the other.
    function invariant_noInstructionSettlesOneLegWithoutTheOther() public view {
        assertFalse(handler.oneLegMoved(), "a settlement did not move exactly both legs");
        assertFalse(handler.failedSettleMovedSomething(), "a failed settlement moved an asset");
        assertFalse(handler.bystanderChanged(), "a settlement changed a third party's balance");
    }

    /// @dev M6: an expired instruction can never settle.
    function invariant_expiredInstructionNeverSettles() public view {
        assertFalse(handler.settledPastExpiry(), "an instruction settled at or after its expiry");
    }

    function invariant_noInstructionSettlesTwice() public view {
        assertFalse(handler.settledTwice(), "an instruction settled twice");
    }

    function invariant_dvpNeverHoldsAssets() public view {
        assertEq(bond.balanceOf(address(dvp)), 0);
        assertEq(cash.balanceOf(address(dvp)), 0);
    }

    function afterInvariant() public {
        emit log_named_uint("settlements", handler.settlements());
        emit log_named_uint("failed settle attempts", handler.failedSettlements());
    }
}
