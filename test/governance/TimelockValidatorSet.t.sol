// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ValidatorSet} from "../../src/ValidatorSet.sol";

/// @notice Integration tests: the real OpenZeppelin TimelockController as owner of
///         ValidatorSet, set up the way the network sets it up. `safe` stands in for the
///         2-of-3 Safe: here it is just the one address with the proposer and canceller
///         roles (the Safe's own threshold is tested against the live network in
///         scripts/deploy-governance.sh).
contract TimelockValidatorSetTest is Test {
    address internal constant SET_ADDRESS = 0x0000000000000000000000000000000000007777;
    uint256 internal constant VALIDATORS_SLOT = 2;
    uint256 internal constant INDEX_PLUS_ONE_SLOT = 3;
    uint256 internal constant DELAY = 60;

    ValidatorSet internal set;
    TimelockController internal timelock;
    address internal genesisOwner = makeAddr("genesisOwner");
    address internal safe = makeAddr("safe");
    address internal setupAdmin = makeAddr("setupAdmin");
    address internal anyone = makeAddr("anyone");
    address[] internal initial;

    function setUp() public {
        vm.etch(SET_ADDRESS, type(ValidatorSet).runtimeCode);
        set = ValidatorSet(SET_ADDRESS);
        _seed(genesisOwner, _validatorsUpTo(4));
        initial = set.getValidators();

        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        executors[0] = address(0); // open executor: anyone may execute a ready operation
        timelock = new TimelockController(DELAY, proposers, executors, setupAdmin);
        // Read the role first: vm.prank applies to the very next call, which would otherwise
        // be the DEFAULT_ADMIN_ROLE() getter.
        bytes32 adminRole = timelock.DEFAULT_ADMIN_ROLE();
        vm.prank(setupAdmin);
        timelock.renounceRole(adminRole, setupAdmin);

        // Handover: the genesis owner nominates the timelock, and the timelock accepts
        // through a Safe-scheduled operation.
        vm.prank(genesisOwner);
        set.transferOwnership(address(timelock));
        _scheduleWaitExecute(abi.encodeCall(ValidatorSet.acceptOwnership, ()), bytes32("handover"));
    }

    // --- setup and handover -----------------------------------------------------------------

    function test_setup_rolesAreAsDesigned() public view {
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)), "open executor");
        assertTrue(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(timelock)), "self-administered");
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), setupAdmin), "setup admin renounced");
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), setupAdmin));
        assertEq(timelock.getMinDelay(), DELAY);
    }

    function test_handover_timelockOwnsValidatorSet() public view {
        assertEq(set.owner(), address(timelock));
        assertEq(set.pendingOwner(), address(0));
    }

    function test_handover_genesisOwnerLosesControl() public {
        vm.startPrank(genesisOwner);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, genesisOwner));
        set.addValidator(makeAddr("validator5"));
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, genesisOwner));
        set.removeValidator(initial[0]);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotOwner.selector, genesisOwner));
        set.transferOwnership(genesisOwner);
        vm.stopPrank();
    }

    function test_setupAdmin_cannotGrantRolesAfterRenouncing() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();
        bytes32 adminRole = timelock.DEFAULT_ADMIN_ROLE();
        vm.prank(setupAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, setupAdmin, adminRole)
        );
        timelock.grantRole(proposerRole, setupAdmin);
    }

    // --- proposing ----------------------------------------------------------------------------

    function test_schedule_onlyTheSafeCanPropose() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes32 role = timelock.PROPOSER_ROLE();
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, anyone, role));
        timelock.schedule(address(set), 0, data, bytes32(0), bytes32("s"), DELAY);
    }

    function test_schedule_revertsBelowMinimumDelay() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, DELAY - 1, DELAY));
        timelock.schedule(address(set), 0, data, bytes32(0), bytes32("s"), DELAY - 1);
    }

    // --- executing ----------------------------------------------------------------------------

    function test_execute_revertsBeforeOperationIsReady() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes32 id = _schedule(data, bytes32("s"));
        assertEq(uint8(timelock.getOperationState(id)), uint8(TimelockController.OperationState.Waiting));

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Ready));
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));
        assertEq(set.validatorCount(), 4);
    }

    function test_execute_byAnyAccountOnceReady() public {
        address v = makeAddr("validator5");
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (v));
        bytes32 id = _schedule(data, bytes32("s"));

        vm.warp(block.timestamp + DELAY);
        assertEq(uint8(timelock.getOperationState(id)), uint8(TimelockController.OperationState.Ready));
        vm.prank(anyone);
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));

        assertTrue(set.isValidator(v));
        assertEq(uint8(timelock.getOperationState(id)), uint8(TimelockController.OperationState.Done));
    }

    /// @dev The executor cannot change what was approved: different calldata hashes to a
    ///      different operation id, which was never scheduled.
    function test_execute_revertsWithAlteredCalldata() public {
        bytes memory approved = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes memory altered = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("attacker node")));
        _schedule(approved, bytes32("s"));
        vm.warp(block.timestamp + DELAY);

        bytes32 alteredId = timelock.hashOperation(address(set), 0, altered, bytes32(0), bytes32("s"));
        assertEq(uint8(timelock.getOperationState(alteredId)), uint8(TimelockController.OperationState.Unset));
        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(alteredId, TimelockController.OperationState.Ready));
        timelock.execute(address(set), 0, altered, bytes32(0), bytes32("s"));
    }

    function test_execute_revertsWithAlteredTargetOrSalt() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        _schedule(data, bytes32("s"));
        vm.warp(block.timestamp + DELAY);

        vm.startPrank(anyone);
        vm.expectRevert();
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("other salt"));
        vm.expectRevert();
        timelock.execute(makeAddr("other target"), 0, data, bytes32(0), bytes32("s"));
        vm.stopPrank();
        assertEq(set.validatorCount(), 4);
    }

    function test_execute_doneOperationCannotRunOrBeScheduledAgain() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes32 id = _scheduleWaitExecute(data, bytes32("s"));

        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Ready));
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));

        vm.prank(safe);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Unset));
        timelock.schedule(address(set), 0, data, bytes32(0), bytes32("s"), DELAY);
    }

    // --- cancellation -------------------------------------------------------------------------

    function test_cancel_cancelledOperationCannotExecute() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes32 id = _schedule(data, bytes32("s"));

        vm.prank(safe);
        timelock.cancel(id);
        assertEq(uint8(timelock.getOperationState(id)), uint8(TimelockController.OperationState.Unset));

        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Ready));
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));
    }

    function test_cancel_onlyTheSafeCanCancel() public {
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        bytes32 id = _schedule(data, bytes32("s"));
        bytes32 role = timelock.CANCELLER_ROLE();
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, anyone, role));
        timelock.cancel(id);
    }

    /// @dev Cancelling returns the id to Unset, so the same operation can be scheduled again,
    ///      but it must wait a full new delay: time served before the cancel does not count.
    function test_cancel_rescheduledOperationWaitsAFullNewDelay() public {
        address v = makeAddr("validator5");
        bytes memory data = abi.encodeCall(ValidatorSet.addValidator, (v));
        bytes32 id = _schedule(data, bytes32("s"));

        vm.warp(block.timestamp + DELAY - 1);
        vm.startPrank(safe);
        timelock.cancel(id);
        bytes32 id2 = _scheduleAsCurrentCaller(data, bytes32("s"));
        vm.stopPrank();
        assertEq(id2, id, "same parameters, same id");

        vm.warp(block.timestamp + 1); // the original delay would have ended here
        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Ready));
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(anyone);
        timelock.execute(address(set), 0, data, bytes32(0), bytes32("s"));
        assertTrue(set.isValidator(v));
    }

    // --- predecessor ordering -----------------------------------------------------------------

    function test_predecessor_dependentOperationCannotRunFirst() public {
        address v5 = makeAddr("validator5");
        bytes memory addData = abi.encodeCall(ValidatorSet.addValidator, (v5));
        bytes memory removeData = abi.encodeCall(ValidatorSet.removeValidator, (initial[0]));

        bytes32 addId = _schedule(addData, bytes32("add"));
        vm.prank(safe);
        timelock.schedule(address(set), 0, removeData, addId, bytes32("remove"), DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.startPrank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexecutedPredecessor.selector, addId));
        timelock.execute(address(set), 0, removeData, addId, bytes32("remove"));

        timelock.execute(address(set), 0, addData, bytes32(0), bytes32("add"));
        timelock.execute(address(set), 0, removeData, addId, bytes32("remove"));
        vm.stopPrank();

        assertTrue(set.isValidator(v5));
        assertFalse(set.isValidator(initial[0]));
        assertEq(set.validatorCount(), 4);
    }

    // --- delay changes ------------------------------------------------------------------------

    function test_updateDelay_onlyThroughTheTimelockItself() public {
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, safe));
        timelock.updateDelay(1);
    }

    function test_updateDelay_waitsOutTheCurrentDelayThenApplies() public {
        bytes memory data = abi.encodeCall(TimelockController.updateDelay, (1 days));
        vm.prank(safe);
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32("delay"), DELAY);
        bytes32 id = timelock.hashOperation(address(timelock), 0, data, bytes32(0), bytes32("delay"));

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(anyone);
        vm.expectRevert(_unexpectedState(id, TimelockController.OperationState.Ready));
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32("delay"));
        assertEq(timelock.getMinDelay(), DELAY);

        vm.warp(block.timestamp + 1);
        vm.prank(anyone);
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32("delay"));
        assertEq(timelock.getMinDelay(), 1 days);

        // The new, longer delay now applies to new operations.
        bytes memory addData = abi.encodeCall(ValidatorSet.addValidator, (makeAddr("validator5")));
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, DELAY, 1 days));
        timelock.schedule(address(set), 0, addData, bytes32(0), bytes32("s"), DELAY);
    }

    // --- rotation as one batch ----------------------------------------------------------------

    /// @dev At exactly 4 validators: add-then-remove in one batch. The 5-validator state exists
    ///      only inside the transaction.
    function test_rotation_atMinimum_addThenRemoveInOneBatch() public {
        address incoming = makeAddr("incoming");
        address outgoing = initial[0];
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(
            abi.encodeCall(ValidatorSet.addValidator, (incoming)),
            abi.encodeCall(ValidatorSet.removeValidator, (outgoing))
        );
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("rotate"), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));

        assertEq(set.validatorCount(), 4);
        assertTrue(set.isValidator(incoming));
        assertFalse(set.isValidator(outgoing));
    }

    function test_rotation_atMinimum_removeFirstBatchReverts() public {
        address incoming = makeAddr("incoming");
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(
            abi.encodeCall(ValidatorSet.removeValidator, (initial[0])),
            abi.encodeCall(ValidatorSet.addValidator, (incoming))
        );
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("rotate"), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        vm.expectRevert(ValidatorSet.AtMinimum.selector);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));
        assertEq(set.getValidators(), initial);
    }

    /// @dev At exactly 32 validators: remove-then-add in one batch.
    function test_rotation_atMaximum_removeThenAddInOneBatch() public {
        address[] memory full = _validatorsUpTo(32);
        _seed(address(timelock), full);
        address incoming = makeAddr("incoming");
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(
            abi.encodeCall(ValidatorSet.removeValidator, (full[7])),
            abi.encodeCall(ValidatorSet.addValidator, (incoming))
        );
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("rotate"), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));

        assertEq(set.validatorCount(), 32);
        assertTrue(set.isValidator(incoming));
        assertFalse(set.isValidator(full[7]));
    }

    function test_rotation_atMaximum_addFirstBatchReverts() public {
        address[] memory full = _validatorsUpTo(32);
        _seed(address(timelock), full);
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(
            abi.encodeCall(ValidatorSet.addValidator, (makeAddr("incoming"))),
            abi.encodeCall(ValidatorSet.removeValidator, (full[7]))
        );
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("rotate"), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        vm.expectRevert(ValidatorSet.AtMaximum.selector);
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));
        assertEq(set.getValidators(), full);
    }

    /// @dev Batch atomicity: the first call (add) succeeds, the second (remove a non-validator)
    ///      reverts. The whole batch must revert: the validator set is byte-for-byte unchanged
    ///      and the operation is still Ready, not Done.
    function test_batchAtomicity_failingSecondCallUndoesTheFirst() public {
        address incoming = makeAddr("incoming");
        address notAValidator = makeAddr("not a validator");
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(
            abi.encodeCall(ValidatorSet.addValidator, (incoming)),
            abi.encodeCall(ValidatorSet.removeValidator, (notAValidator))
        );
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32("rotate"), DELAY);
        bytes32 id = timelock.hashOperationBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));
        vm.warp(block.timestamp + DELAY);

        bytes memory before = abi.encode(set.getValidators());
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(ValidatorSet.NotValidator.selector, notAValidator));
        timelock.executeBatch(targets, values, payloads, bytes32(0), bytes32("rotate"));

        assertEq(abi.encode(set.getValidators()), before, "validator set unchanged");
        assertFalse(set.isValidator(incoming), "the successful first call was undone");
        assertEq(uint8(timelock.getOperationState(id)), uint8(TimelockController.OperationState.Ready));
    }

    // --- gas ----------------------------------------------------------------------------------

    /// @dev The largest contracts this project deploys itself must fit in one transaction
    ///      under the network's EIP-7825 cap of 2^24 gas.
    function test_gas_timelockDeploymentFitsUnderPerTransactionCap() public {
        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        uint256 gasBefore = gasleft();
        new TimelockController(DELAY, proposers, executors, setupAdmin);
        uint256 used = gasBefore - gasleft();
        // Execution gas only; intrinsic and calldata gas for ~8 kB of init code add < 0.3M.
        assertLt(used + 300_000, 16_777_216);
    }

    // --- helpers ------------------------------------------------------------------------------

    function _schedule(bytes memory data, bytes32 salt) internal returns (bytes32 id) {
        vm.prank(safe);
        timelock.schedule(address(set), 0, data, bytes32(0), salt, DELAY);
        id = timelock.hashOperation(address(set), 0, data, bytes32(0), salt);
    }

    function _scheduleAsCurrentCaller(bytes memory data, bytes32 salt) internal returns (bytes32 id) {
        timelock.schedule(address(set), 0, data, bytes32(0), salt, DELAY);
        id = timelock.hashOperation(address(set), 0, data, bytes32(0), salt);
    }

    function _scheduleWaitExecute(bytes memory data, bytes32 salt) internal returns (bytes32 id) {
        id = _schedule(data, salt);
        vm.warp(block.timestamp + DELAY);
        vm.prank(anyone);
        timelock.execute(address(set), 0, data, bytes32(0), salt);
    }

    function _batch(bytes memory first, bytes memory second)
        internal
        view
        returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads)
    {
        targets = new address[](2);
        targets[0] = address(set);
        targets[1] = address(set);
        values = new uint256[](2);
        payloads = new bytes[](2);
        payloads[0] = first;
        payloads[1] = second;
    }

    /// @dev OpenZeppelin encodes the states it expected as a bitmap, one bit per enum position.
    function _unexpectedState(bytes32 id, TimelockController.OperationState expected)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(
            TimelockController.TimelockUnexpectedOperationState.selector, id, bytes32(1 << uint8(expected))
        );
    }

    function _validatorsUpTo(uint256 n) internal returns (address[] memory validators) {
        validators = new address[](n);
        for (uint256 i = 0; i < n; ++i) {
            validators[i] = makeAddr(string.concat("validator", vm.toString(i + 1)));
        }
    }

    function _seed(address owner_, address[] memory validators) internal {
        vm.store(address(set), bytes32(uint256(0)), bytes32(uint256(uint160(owner_))));
        vm.store(address(set), bytes32(VALIDATORS_SLOT), bytes32(validators.length));
        uint256 base = uint256(keccak256(abi.encode(VALIDATORS_SLOT)));
        for (uint256 i = 0; i < validators.length; ++i) {
            vm.store(address(set), bytes32(base + i), bytes32(uint256(uint160(validators[i]))));
            vm.store(address(set), keccak256(abi.encode(validators[i], INDEX_PLUS_ONE_SLOT)), bytes32(i + 1));
        }
    }
}
