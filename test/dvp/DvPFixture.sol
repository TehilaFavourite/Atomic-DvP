// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BondFixture} from "../bond/BondFixture.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";
import {DvP, ITransferFrom} from "../../src/dvp/DvP.sol";

/// @notice Full system: bond stack, cash token and DvP. Alice sells bonds, Bob buys with cash.
abstract contract DvPFixture is BondFixture {
    address internal issuer = makeAddr("issuer");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");

    TokenisedDeposit internal cash;
    DvP internal dvp;

    uint256 internal constant ALICE_BONDS = 100;
    uint256 internal constant BOB_CASH = 50_000_00;
    uint256 internal constant BOND_AMOUNT = 10;
    uint256 internal constant CASH_AMOUNT = 9_850_00;
    bytes32 internal constant ID = keccak256("trade-1");
    uint64 internal expiry;

    function _deployAll() internal {
        _deployBond();
        cash = new TokenisedDeposit(governance, "Sterling Deposit Token", "GBPD");
        dvp = new DvP(governance, ITransferFrom(address(bond)), ITransferFrom(address(cash)));

        vm.startPrank(governance);
        cash.addAgent(issuer);
        dvp.addAgent(operator);
        vm.stopPrank();

        vm.prank(tokenAgent);
        bond.mint(alice, ALICE_BONDS);
        vm.startPrank(issuer);
        cash.setAllowed(alice, true);
        cash.setAllowed(bob, true);
        cash.mint(bob, BOB_CASH);
        vm.stopPrank();

        vm.prank(alice);
        bond.approve(address(dvp), type(uint256).max);
        vm.prank(bob);
        cash.approve(address(dvp), type(uint256).max);

        expiry = uint64(block.timestamp + 1 days);
    }

    /// @dev Order ids for an instruction in these tests: unique per instruction id.
    function _so(bytes32 id) internal pure returns (bytes32) {
        return keccak256(abi.encode(id, "sell"));
    }

    function _bo(bytes32 id) internal pure returns (bytes32) {
        return keccak256(abi.encode(id, "buy"));
    }

    function _propose(bytes32 id) internal {
        vm.prank(operator);
        dvp.propose(id, _so(id), _bo(id), alice, bob, BOND_AMOUNT, CASH_AMOUNT, expiry);
    }

    function _proposeAndAffirm(bytes32 id) internal {
        _propose(id);
        vm.prank(alice);
        dvp.affirm(id);
        vm.prank(bob);
        dvp.affirm(id);
    }

    function _assertNothingMoved() internal view {
        assertEq(bond.balanceOf(alice), ALICE_BONDS, "seller bonds");
        assertEq(bond.balanceOf(bob), 0, "buyer bonds");
        assertEq(cash.balanceOf(bob), BOB_CASH, "buyer cash");
        assertEq(cash.balanceOf(alice), 0, "seller cash");
    }

    function _assertSettledOnce() internal view {
        assertEq(bond.balanceOf(alice), ALICE_BONDS - BOND_AMOUNT, "seller bonds");
        assertEq(bond.balanceOf(bob), BOND_AMOUNT, "buyer bonds");
        assertEq(cash.balanceOf(bob), BOB_CASH - CASH_AMOUNT, "buyer cash");
        assertEq(cash.balanceOf(alice), CASH_AMOUNT, "seller cash");
    }
}
