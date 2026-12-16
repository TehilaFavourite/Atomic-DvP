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
    // removeValidator
    // ---------------------------------------------------------------------------------------

    function test_removeValidator_middleSwapsLastIntoGap() public {
        address[] memory six = _validatorsUpTo(6);
        _seed(owner, six);
        address removed = six[1];
        address moved = six[5];

        vm.expectEmit(address(set));
        emit ValidatorSet.ValidatorRemoved(removed);
        vm.prank(owner);
        set.removeValidator(removed);

        address[] memory got = set.getValidators();
        assertEq(got.length, 5);
        assertEq(got[0], six[0]);
        assertEq(got[1], moved, "last validator moves into the gap");
        assertEq(got[2], six[2]);
        assertEq(got[3], six[3]);
        assertEq(got[4], six[4]);

        assertEq(_storedIndexPlusOne(moved), 2, "moved validator's slot points at its new index");
        assertEq(_storedIndexPlusOne(removed), 0, "removed validator's slot is cleared");
    }

    function test_removeValidator_indexZero() public {
        address[] memory five = _validatorsUpTo(5);
        _seed(owner, five);

        vm.prank(owner);
        set.removeValidator(five[0]);

        address[] memory got = set.getValidators();
        assertEq(got.length, 4);
        assertEq(got[0], five[4], "last validator moves to index 0");
        assertEq(got[1], five[1]);
        assertEq(got[2], five[2]);
        assertEq(got[3], five[3]);

        assertEq(_storedIndexPlusOne(five[4]), 1);
        assertEq(_storedIndexPlusOne(five[0]), 0);
    }

    function test_removeValidator_lastElementNeedsNoSwap() public {
        address[] memory five = _validatorsUpTo(5);
        _seed(owner, five);

        vm.prank(owner);
        set.removeValidator(five[4]);

        assertEq(set.getValidators(), initial, "the first four are untouched and in order");
        for (uint256 i = 0; i < 4; ++i) {
            assertEq(_storedIndexPlusOne(five[i]), i + 1);
        }
        assertEq(_storedIndexPlusOne(five[4]), 0);
    }

    function test_removeValidator_revertsAtMinimum() public {
        vm.prank(owner);
        vm.expectRevert(ValidatorSet.AtMinimum.selector);
        set.removeValidator(initial[0]);
    }

    function test_removeValidator_revertsForNonValidator() public {
        _seed(owner, _validatorsUpTo(5));
        address stranger = makeAddr("not a validator");

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotValidator.selector, stranger));
        set.removeValidator(stranger);
    }

    function test_removeValidator_zeroAddressIsNotAValidator() public {
        _seed(owner, _validatorsUpTo(5));

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotValidator.selector, address(0)));
        set.removeValidator(address(0));
    }

    function test_removeValidator_nonValidatorAtMinimumGetsNotValidator() public {
        address stranger = makeAddr("not a validator");

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotValidator.selector, stranger));
        set.removeValidator(stranger);
    }

    function test_removeValidator_removedValidatorCanBeAddedAgain() public {
        address[] memory five = _validatorsUpTo(5);
        _seed(owner, five);

        vm.startPrank(owner);
        set.removeValidator(five[0]);
        set.addValidator(five[0]);
        vm.stopPrank();

        address[] memory got = set.getValidators();
        assertEq(got.length, 5);
        assertEq(got[0], five[4], "v5 moved into index 0 on removal");
        assertEq(got[4], five[0]);
        assertEq(_storedIndexPlusOne(five[4]), 1, "v5's slot must follow it to index 0");
        assertEq(_storedIndexPlusOne(five[0]), 5);
    }

    function testFuzz_removeValidator_revertsForNonOwner(address caller, uint256 which) public {
        vm.assume(caller != owner);
        _seed(owner, _validatorsUpTo(5));
        address target = initial[bound(which, 0, initial.length - 1)];

        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, caller));
        set.removeValidator(target);
    }

    // ---------------------------------------------------------------------------------------
    // Rotation (two separate calls; batch atomicity is covered by a timelock integration test)
    // ---------------------------------------------------------------------------------------

    function test_rotation_atMinimumRemoveFirstReverts() public {
        vm.prank(owner);
        vm.expectRevert(ValidatorSet.AtMinimum.selector);
        set.removeValidator(initial[0]);
    }

    function test_rotation_atMinimumAddThenRemove() public {
        address incoming = makeAddr("incoming");
        address outgoing = initial[0];

        vm.startPrank(owner);
        set.addValidator(incoming);
        set.removeValidator(outgoing);
        vm.stopPrank();

        address[] memory got = set.getValidators();
        assertEq(got.length, 4);
        assertEq(got[0], incoming, "incoming was last, so it moves into outgoing's slot");
        assertEq(got[1], initial[1]);
        assertEq(got[2], initial[2]);
        assertEq(got[3], initial[3]);
        assertEq(_storedIndexPlusOne(incoming), 1);
        assertEq(_storedIndexPlusOne(outgoing), 0);
    }

    function test_rotation_atMaximumAddFirstReverts() public {
        _seed(owner, _validatorsUpTo(32));

        vm.prank(owner);
        vm.expectRevert(ValidatorSet.AtMaximum.selector);
        set.addValidator(makeAddr("incoming"));
    }

    function test_rotation_atMaximumRemoveThenAdd() public {
        address[] memory full = _validatorsUpTo(32);
        _seed(owner, full);
        address incoming = makeAddr("incoming");
        address outgoing = full[10];

        vm.startPrank(owner);
        set.removeValidator(outgoing);
        set.addValidator(incoming);
        vm.stopPrank();

        address[] memory got = set.getValidators();
        assertEq(got.length, 32);
        assertEq(got[10], full[31], "last moved into the gap");
        assertEq(got[31], incoming, "incoming appended at the end");
        assertEq(_storedIndexPlusOne(full[31]), 11);
        assertEq(_storedIndexPlusOne(incoming), 32);
        assertEq(_storedIndexPlusOne(outgoing), 0);
    }

    // ---------------------------------------------------------------------------------------
    // Ownership
    // ---------------------------------------------------------------------------------------

    function test_transferOwnership_setsPendingOnlyAndEmits() public {
        address next = makeAddr("timelock");

        vm.expectEmit(address(set));
        emit ValidatorSet.OwnershipTransferStarted(owner, next);
        vm.prank(owner);
        set.transferOwnership(next);

        assertEq(set.pendingOwner(), next);
        assertEq(set.owner(), owner, "owner is unchanged until acceptance");
    }

    function test_acceptOwnership_movesOwnershipAndClearsPending() public {
        address next = makeAddr("timelock");
        vm.prank(owner);
        set.transferOwnership(next);

        vm.expectEmit(address(set));
        emit ValidatorSet.OwnershipTransferred(owner, next);
        vm.prank(next);
        set.acceptOwnership();

        assertEq(set.owner(), next);
        assertEq(set.pendingOwner(), address(0));
    }

    /// @dev The genesis-owner handover: after acceptance the old owner has no authority left.
    function test_acceptOwnership_previousOwnerLosesControl() public {
        address next = makeAddr("timelock");
        vm.prank(owner);
        set.transferOwnership(next);
        vm.prank(next);
        set.acceptOwnership();

        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, owner));
        set.addValidator(makeAddr("validator5"));
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, owner));
        set.removeValidator(initial[0]);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, owner));
        set.transferOwnership(owner);
        vm.stopPrank();

        vm.prank(next);
        set.addValidator(makeAddr("validator5"));
        assertEq(set.validatorCount(), 5);
    }

    function test_transferOwnership_replacesEarlierNomination() public {
        address wrong = makeAddr("typo");
        address right = makeAddr("timelock");
        vm.startPrank(owner);
        set.transferOwnership(wrong);
        set.transferOwnership(right);
        vm.stopPrank();

        vm.prank(wrong);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotPendingOwner.selector, wrong));
        set.acceptOwnership();
    }

    function test_transferOwnership_zeroCancelsButNeverRenounces() public {
        address next = makeAddr("timelock");
        vm.startPrank(owner);
        set.transferOwnership(next);
        set.transferOwnership(address(0));
        vm.stopPrank();
        assertEq(set.pendingOwner(), address(0));

        vm.prank(next);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotPendingOwner.selector, next));
        set.acceptOwnership();

        // The zero address can never accept, so owner never becomes zero.
        vm.prank(address(0));
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotPendingOwner.selector, address(0)));
        set.acceptOwnership();
        assertEq(set.owner(), owner);
    }

    function test_renounceOwnership_doesNotExist() public {
        vm.prank(owner);
        (bool ok,) = address(set).call(abi.encodeWithSignature("renounceOwnership()"));
        assertFalse(ok, "no renounce function: the call hits no selector and reverts");
        assertEq(set.owner(), owner);
    }

    function testFuzz_transferOwnership_revertsForNonOwner(address caller, address next) public {
        vm.assume(caller != owner);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, caller));
        set.transferOwnership(next);
    }

    function testFuzz_acceptOwnership_revertsForAnyoneButPending(address caller) public {
        address next = makeAddr("timelock");
        vm.assume(caller != next);
        vm.prank(owner);
        set.transferOwnership(next);

        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotPendingOwner.selector, caller));
        set.acceptOwnership();
    }

    function test_acceptOwnership_revertsWithNoTransferInProgress() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotPendingOwner.selector, owner));
        set.acceptOwnership();
    }

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    function test_isValidator_tracksAddAndRemove() public {
        address v = makeAddr("validator5");
        for (uint256 i = 0; i < initial.length; ++i) {
            assertTrue(set.isValidator(initial[i]), "index 0 must count too");
        }
        assertFalse(set.isValidator(v));
        assertFalse(set.isValidator(address(0)));

        vm.startPrank(owner);
        set.addValidator(v);
        assertTrue(set.isValidator(v));
        set.removeValidator(initial[0]);
        vm.stopPrank();
        assertFalse(set.isValidator(initial[0]));
        assertTrue(set.isValidator(v), "moved validator is still a validator");
    }

    function test_validatorCount_matchesGetValidatorsLength() public {
        assertEq(set.validatorCount(), 4);
        vm.prank(owner);
        set.addValidator(makeAddr("validator5"));
        assertEq(set.validatorCount(), set.getValidators().length);
        assertEq(set.validatorCount(), 5);
    }

    // ---------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------

    /// @dev validator1 .. validatorN, matching the names used in `setUp`.
    function _validatorsUpTo(uint256 n) internal returns (address[] memory validators) {
        validators = new address[](n);
        for (uint256 i = 0; i < n; ++i) {
            validators[i] = makeAddr(string.concat("validator", vm.toString(i + 1)));
        }
    }

    /// @dev Reads `_indexPlusOne[v]` straight from its storage slot.
    function _storedIndexPlusOne(address v) internal view returns (uint256) {
        return uint256(vm.load(address(set), keccak256(abi.encode(v, INDEX_PLUS_ONE_SLOT))));
    }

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
