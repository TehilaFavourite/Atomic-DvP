// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {TokenisedDeposit} from "../../src/cash/TokenisedDeposit.sol";

/// @notice Random customer and issuer actions over a fixed pool of accounts.
contract CashHandler is Test {
    TokenisedDeposit internal cash;
    address internal issuer;
    address[] public accounts;

    uint256 public minted;
    uint256 public burned;
    bool public creditedUnapproved;
    bool public debitedUnapprovedByTransfer;

    constructor(TokenisedDeposit cash_, address issuer_, address[] memory accounts_) {
        cash = cash_;
        issuer = issuer_;
        accounts = accounts_;
    }

    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    function _a(uint256 seed) internal view returns (address) {
        return accounts[bound(seed, 0, accounts.length - 1)];
    }

    /// @dev Performs the call, then checks every balance change against the allowlist.
    ///      `isTransfer` marks customer transfers, where a debit also requires approval.
    function _act(address caller, bytes memory data, bool isTransfer) internal returns (bool ok) {
        uint256 n = accounts.length;
        uint256[] memory before = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            before[i] = cash.balanceOf(accounts[i]);
        }
        vm.prank(caller);
        (ok,) = address(cash).call(data);
        if (!ok) return false;
        for (uint256 i = 0; i < n; ++i) {
            uint256 nowBal = cash.balanceOf(accounts[i]);
            if (nowBal > before[i] && !cash.isAllowed(accounts[i])) creditedUnapproved = true;
            if (isTransfer && nowBal < before[i] && !cash.isAllowed(accounts[i])) debitedUnapprovedByTransfer = true;
        }
    }

    function transfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _a(from);
        amount = bound(amount, 0, cash.balanceOf(f) + 1);
        _act(f, abi.encodeCall(TokenisedDeposit.transfer, (_a(to), amount)), true);
    }

    function transferFrom(uint256 from, uint256 to, uint256 spender, uint256 amount) external {
        address f = _a(from);
        address s = _a(spender);
        amount = bound(amount, 0, cash.balanceOf(f) + 1);
        vm.prank(f);
        cash.approve(s, amount);
        _act(s, abi.encodeCall(TokenisedDeposit.transferFrom, (f, _a(to), amount)), true);
    }

    function mint(uint256 to, uint256 amount) external {
        amount = bound(amount, 0, 1e12);
        if (_act(issuer, abi.encodeCall(TokenisedDeposit.mint, (_a(to), amount)), false)) minted += amount;
    }

    function burn(uint256 from, uint256 amount) external {
        address f = _a(from);
        amount = bound(amount, 0, cash.balanceOf(f) + 1);
        if (_act(issuer, abi.encodeCall(TokenisedDeposit.burn, (f, amount)), false)) burned += amount;
    }

    function setAllowed(uint256 who, bool allowed) external {
        vm.prank(issuer);
        try cash.setAllowed(_a(who), allowed) {} catch {}
    }
}

contract TokenisedDepositInvariantTest is Test {
    TokenisedDeposit internal cash;
    CashHandler internal handler;

    function setUp() public {
        address governance = makeAddr("governance");
        address issuer = makeAddr("issuer");
        cash = new TokenisedDeposit(governance, "Sterling Deposit Token", "GBPD");
        vm.prank(governance);
        cash.addAgent(issuer);

        address[] memory accounts = new address[](6);
        accounts[0] = makeAddr("alice");
        accounts[1] = makeAddr("bob");
        accounts[2] = makeAddr("carol");
        accounts[3] = makeAddr("dave");
        accounts[4] = makeAddr("erin");
        accounts[5] = address(0);
        handler = new CashHandler(cash, issuer, accounts);
        targetContract(address(handler));
    }

    /// @dev Supply only changes through mint and burn, and always equals the sum of balances.
    function invariant_supplyIsConservedAndEqualsSumOfBalances() public view {
        assertEq(cash.totalSupply(), handler.minted() - handler.burned());
        uint256 sum;
        uint256 n = handler.accountCount();
        for (uint256 i = 0; i < n; ++i) {
            sum += cash.balanceOf(handler.accounts(i));
        }
        assertEq(sum, cash.totalSupply());
    }

    function invariant_onlyApprovedAccountsAreCredited() public view {
        assertFalse(handler.creditedUnapproved(), "an unapproved account received cash");
    }

    function invariant_unapprovedAccountsCannotPay() public view {
        assertFalse(handler.debitedUnapprovedByTransfer(), "an unapproved account sent cash");
    }

    function invariant_zeroAddressIsNeverApprovedOrFunded() public view {
        assertFalse(cash.isAllowed(address(0)));
        assertEq(cash.balanceOf(address(0)), 0);
    }
}
