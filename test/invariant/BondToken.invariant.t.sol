// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {BondFixture} from "../bond/BondFixture.sol";
import {BondToken} from "../../src/bond/BondToken.sol";
import {IdentityRegistry} from "../../src/bond/IdentityRegistry.sol";
import {Compliance} from "../../src/bond/Compliance.sol";

/// @notice Random investor, agent and KYC actions over a fixed pool of wallets.
/// @dev Tracks `minted` and `burned`, and records a violation whenever a wallet's balance
///      rises while it is not verified.
contract BondHandler is Test {
    BondToken internal bond;
    IdentityRegistry internal registry;
    Compliance internal compliance;
    address internal governance;
    address internal kycAgent;
    address internal tokenAgent;

    address[] public wallets;
    uint256 public minted;
    uint256 public burned;
    bool public creditedUnverified;
    bool public creditedOverMax;
    uint256 public transfersOk;

    constructor(
        BondToken bond_,
        IdentityRegistry registry_,
        Compliance compliance_,
        address governance_,
        address kycAgent_,
        address tokenAgent_,
        address[] memory wallets_
    ) {
        bond = bond_;
        registry = registry_;
        compliance = compliance_;
        governance = governance_;
        kycAgent = kycAgent_;
        tokenAgent = tokenAgent_;
        wallets = wallets_;
    }

    function walletCount() external view returns (uint256) {
        return wallets.length;
    }

    function _w(uint256 seed) internal view returns (address) {
        return wallets[bound(seed, 0, wallets.length - 1)];
    }

    /// @dev Runs `action` already encoded as a call to the bond from `caller`, then checks
    ///      that any wallet whose balance rose was verified (and, for investor transfers and
    ///      mints, within the holding limit).
    function _act(address caller, bytes memory data, bool complianceApplies) internal returns (bool ok) {
        uint256 n = wallets.length;
        uint256[] memory before = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            before[i] = bond.balanceOf(wallets[i]);
        }
        vm.prank(caller);
        (ok,) = address(bond).call(data);
        if (!ok) return false;
        uint256 max = compliance.maxBalance();
        for (uint256 i = 0; i < n; ++i) {
            uint256 nowBal = bond.balanceOf(wallets[i]);
            if (nowBal > before[i]) {
                if (!registry.isVerified(wallets[i])) creditedUnverified = true;
                if (complianceApplies && max != 0 && nowBal > max) creditedOverMax = true;
            }
        }
    }

    function transfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _w(from);
        amount = bound(amount, 0, bond.balanceOf(f) + 1);
        if (_act(f, abi.encodeCall(BondToken.transfer, (_w(to), amount)), true)) ++transfersOk;
    }

    function transferFrom(uint256 from, uint256 to, uint256 spender, uint256 amount) external {
        address f = _w(from);
        address s = _w(spender);
        amount = bound(amount, 0, bond.balanceOf(f) + 1);
        vm.prank(f);
        bond.approve(s, amount);
        if (_act(s, abi.encodeCall(BondToken.transferFrom, (f, _w(to), amount)), true)) ++transfersOk;
    }

    function mint(uint256 to, uint256 amount) external {
        amount = bound(amount, 0, 1_000_000);
        if (_act(tokenAgent, abi.encodeCall(BondToken.mint, (_w(to), amount)), true)) minted += amount;
    }

    function burn(uint256 from, uint256 amount) external {
        address f = _w(from);
        amount = bound(amount, 0, bond.balanceOf(f) + 1);
        if (_act(tokenAgent, abi.encodeCall(BondToken.burn, (f, amount)), false)) burned += amount;
    }

    function forcedTransfer(uint256 from, uint256 to, uint256 amount) external {
        address f = _w(from);
        amount = bound(amount, 0, bond.balanceOf(f) + 1);
        _act(tokenAgent, abi.encodeCall(BondToken.forcedTransfer, (f, _w(to), amount)), false);
    }

    function setFrozen(uint256 who, bool frozen) external {
        vm.prank(tokenAgent);
        bond.setAddressFrozen(_w(who), frozen);
    }

    function setPaused(bool paused) external {
        vm.prank(tokenAgent);
        if (paused) bond.pause();
        else bond.unpause();
    }

    function register(uint256 who, uint16 country, uint256 lifetime) external {
        lifetime = bound(lifetime, 1, 30 days);
        vm.prank(kycAgent);
        try registry.registerIdentity(_w(who), uint16(bound(country, 1, 3)), uint64(block.timestamp + lifetime)) {}
            catch {}
    }

    function deregister(uint256 who) external {
        vm.prank(kycAgent);
        try registry.deleteIdentity(_w(who)) {} catch {}
    }

    function setRules(uint16 country, bool blocked, uint256 max) external {
        vm.startPrank(governance);
        compliance.setCountryBlocked(uint16(bound(country, 1, 3)), blocked);
        compliance.setMaxBalance(bound(max, 0, 2_000_000));
        vm.stopPrank();
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 1, 10 days));
    }
}

contract BondTokenInvariantTest is BondFixture {
    BondHandler internal handler;

    function setUp() public {
        _deployBond();
        address[] memory wallets = new address[](6);
        wallets[0] = alice;
        wallets[1] = bob;
        wallets[2] = mallory;
        wallets[3] = makeAddr("carol");
        wallets[4] = makeAddr("dave");
        wallets[5] = address(0);
        handler = new BondHandler(bond, registry, compliance, governance, kycAgent, tokenAgent, wallets);
        targetContract(address(handler));
    }

    /// @dev Supply only changes through mint and burn, and always equals the sum of balances.
    function invariant_supplyIsConservedAndEqualsSumOfBalances() public view {
        assertEq(bond.totalSupply(), handler.minted() - handler.burned());
        uint256 sum;
        uint256 n = handler.walletCount();
        for (uint256 i = 0; i < n; ++i) {
            sum += bond.balanceOf(handler.wallets(i));
        }
        assertEq(sum, bond.totalSupply());
    }

    /// @dev No path (transfer, transferFrom, mint, forcedTransfer) credits an unverified wallet.
    function invariant_onlyVerifiedWalletsAreCredited() public view {
        assertFalse(handler.creditedUnverified(), "an unverified wallet received bonds");
    }

    /// @dev No investor transfer or mint lifts a wallet above the holding limit in force.
    function invariant_holdingLimitRespected() public view {
        assertFalse(handler.creditedOverMax(), "a wallet was credited above maxBalance");
    }

    function invariant_zeroAddressHoldsNothing() public view {
        assertEq(bond.balanceOf(address(0)), 0);
    }
}
