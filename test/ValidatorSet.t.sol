// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ValidatorSet} from "../src/ValidatorSet.sol";

/// @notice Unit tests for ValidatorSet. The contract is set up the way genesis sets it up:
///         runtime code placed at an address, initial state written straight into storage,
///         and no constructor.
contract ValidatorSetTest is Test {
    /// @dev Same style of fixed address a genesis `alloc` entry would use.
    address internal constant SET_ADDRESS = 0x0000000000000000000000000000000000007777;

    /// @dev Storage slots from `forge inspect ValidatorSet storageLayout`. `test_seed_*` fails if
    ///      these stop matching the contract.
    uint256 internal constant OWNER_SLOT = 0;
    uint256 internal constant VALIDATORS_SLOT = 2;
    uint256 internal constant INDEX_PLUS_ONE_SLOT = 3;

    ValidatorSet internal set;
    address internal owner = makeAddr("owner");
    address[] internal initial;

    function setUp() public {
        // type(...).runtimeCode does not compile for a contract with immutables, so this line
        // also guards the "no immutables" rule.
        vm.etch(SET_ADDRESS, type(ValidatorSet).runtimeCode);
        set = ValidatorSet(SET_ADDRESS);

        for (uint256 i = 1; i <= 4; ++i) {
            initial.push(makeAddr(string.concat("validator", vm.toString(i))));
        }
        _seed(owner, initial);
    }

    // ---------------------------------------------------------------------------------------
    // Setup sanity
    // ---------------------------------------------------------------------------------------

    function test_seed_matchesStorageLayout() public view {
        assertEq(set.owner(), owner);
        assertEq(set.pendingOwner(), address(0));
        assertEq(set.getValidators(), initial);
    }

    // ---------------------------------------------------------------------------------------
    // addValidator
    // ---------------------------------------------------------------------------------------

    function test_addValidator_appendsAndEmits() public {
        address v = makeAddr("validator5");

        vm.expectEmit(address(set));
        emit ValidatorSet.ValidatorAdded(v);
        vm.prank(owner);
        set.addValidator(v);

        address[] memory got = set.getValidators();
        assertEq(got.length, 5);
        for (uint256 i = 0; i < 4; ++i) {
            assertEq(got[i], initial[i]);
        }
        assertEq(got[4], v);
    }

    function test_addValidator_recordsIndexForNewValidator() public {
        address v = makeAddr("validator5");
        vm.startPrank(owner);
        set.addValidator(v);

        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.AlreadyValidator.selector, v));
        set.addValidator(v);
        vm.stopPrank();
    }

    /// @dev Reads the private mapping slot directly. The behavioural tests cannot tell index + 1
    ///      from a plain index here, because a newly added validator never lands at index 0.
    function test_addValidator_storesIndexPlusOneInMappingSlot() public {
        vm.startPrank(owner);
        for (uint256 i = 5; i <= 6; ++i) {
            address v = makeAddr(string.concat("validator", vm.toString(i)));
            set.addValidator(v);

            uint256 stored = uint256(vm.load(address(set), keccak256(abi.encode(v, INDEX_PLUS_ONE_SLOT))));
            assertEq(stored, set.getValidators().length, "indexPlusOne must equal the new length");
            assertEq(stored, i, "validator i is stored at index i - 1");
        }
        vm.stopPrank();
    }

    function test_addValidator_revertsForEveryExistingValidator() public {
        vm.startPrank(owner);
        // Index 0 is the case a plain (not plus-one) index would get wrong.
        for (uint256 i = 0; i < initial.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(ValidatorSet.AlreadyValidator.selector, initial[i]));
            set.addValidator(initial[i]);
        }
        vm.stopPrank();
    }

    function test_addValidator_revertsForZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(ValidatorSet.ZeroAddress.selector);
        set.addValidator(address(0));
    }

    function test_addValidator_fillsToMaximumThenReverts() public {
        vm.startPrank(owner);
        for (uint256 i = 5; i <= set.MAX_VALIDATORS(); ++i) {
            set.addValidator(makeAddr(string.concat("validator", vm.toString(i))));
        }
        assertEq(set.getValidators().length, set.MAX_VALIDATORS());

        vm.expectRevert(ValidatorSet.AtMaximum.selector);
        set.addValidator(makeAddr("one too many"));
        vm.stopPrank();
    }

    function test_addValidator_nonOwnerGetsNotOwnerBeforeArgumentChecks() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, stranger));
        set.addValidator(address(0));
    }

    function testFuzz_addValidator_revertsForNonOwner(address caller, address v) public {
        vm.assume(caller != owner);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, caller));
        set.addValidator(v);
    }

    function testFuzz_addValidator_acceptsAnyNewNonZeroAddress(address v) public {
        vm.assume(v != address(0));
        for (uint256 i = 0; i < initial.length; ++i) {
            vm.assume(v != initial[i]);
        }

        vm.prank(owner);
        set.addValidator(v);

        address[] memory got = set.getValidators();
        assertEq(got.length, 5);
        assertEq(got[4], v);
    }

    // ---------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------

    /// @dev Writes owner and validators into storage the way the genesis generator will.
    function _seed(address owner_, address[] memory validators) internal {
        vm.store(address(set), bytes32(OWNER_SLOT), bytes32(uint256(uint160(owner_))));
        vm.store(address(set), bytes32(VALIDATORS_SLOT), bytes32(validators.length));

        uint256 base = uint256(keccak256(abi.encode(VALIDATORS_SLOT)));
        for (uint256 i = 0; i < validators.length; ++i) {
            vm.store(address(set), bytes32(base + i), bytes32(uint256(uint160(validators[i]))));
            vm.store(address(set), keccak256(abi.encode(validators[i], INDEX_PLUS_ONE_SLOT)), bytes32(i + 1));
        }
    }
}
