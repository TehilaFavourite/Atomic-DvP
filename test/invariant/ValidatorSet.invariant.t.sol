// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ValidatorSet} from "../../src/ValidatorSet.sol";

/// @notice Drives ValidatorSet through random sequences of owner and non-owner calls.
/// @dev Addresses come from a fixed pool, so adds and removes hit existing validators often
///      enough to exercise the duplicate, swap-and-pop and bound paths. Expected reverts are
///      caught and ignored; the invariants check the resulting state.
contract ValidatorSetHandler is Test {
    ValidatorSet public immutable set;

    /// @dev Candidate validators. Index 0 is the zero address, to hit the ZeroAddress path.
    address[] public pool;

    /// @dev Candidate owners. `ghostOwner` is the handler's own record of who owns the set.
    address[] public owners;
    address public ghostOwner;
    address public ghostPending;

    /// @dev Set if a call from a non-owner changed any state.
    bool public unauthorizedChange;

    /// @dev Counts, so a run that never reaches the interesting paths is visible.
    uint256 public adds;
    uint256 public removes;
    uint256 public handovers;

    constructor(ValidatorSet set_, address owner_, address[] memory pool_) {
        set = set_;
        ghostOwner = owner_;
        pool.push(address(0));
        for (uint256 i = 0; i < pool_.length; ++i) {
            pool.push(pool_[i]);
        }
        owners.push(owner_);
        owners.push(makeAddr("owner2"));
        owners.push(makeAddr("owner3"));
    }

    function poolLength() external view returns (uint256) {
        return pool.length;
    }

    function addValidator(uint256 which) external {
        address v = pool[bound(which, 0, pool.length - 1)];
        vm.prank(ghostOwner);
        try set.addValidator(v) {
            ++adds;
        } catch {}
    }

    function removeValidator(uint256 which) external {
        address v = pool[bound(which, 0, pool.length - 1)];
        vm.prank(ghostOwner);
        try set.removeValidator(v) {
            ++removes;
        } catch {}
    }

    function transferOwnership(uint256 which) external {
        address next = owners[bound(which, 0, owners.length - 1)];
        vm.prank(ghostOwner);
        set.transferOwnership(next);
        ghostPending = next;
    }

    function acceptOwnership(uint256 which) external {
        address caller = owners[bound(which, 0, owners.length - 1)];
        vm.prank(caller);
        try set.acceptOwnership() {
            ghostOwner = caller;
            ghostPending = address(0);
            ++handovers;
        } catch {}
    }

    /// @dev A random non-owner tries every state-changing function. None may change state.
    function strangerCalls(address caller, uint256 which) external {
        if (caller == ghostOwner) return;
        bytes32 before = _stateHash();
        address v = pool[bound(which, 0, pool.length - 1)];

        vm.startPrank(caller);
        try set.addValidator(v) {} catch {}
        try set.removeValidator(v) {} catch {}
        try set.transferOwnership(caller) {} catch {}
        // acceptOwnership by the real pending owner is a legitimate change, so skip it.
        if (caller != ghostPending) {
            try set.acceptOwnership() {} catch {}
        }
        vm.stopPrank();

        if (_stateHash() != before) unauthorizedChange = true;
    }

    function _stateHash() internal view returns (bytes32) {
        return keccak256(abi.encode(set.owner(), set.pendingOwner(), set.getValidators()));
    }
}

/// @notice Invariants from docs/decisions.md, "M0: Validator contract design".
contract ValidatorSetInvariantTest is Test {
    address internal constant SET_ADDRESS = 0x0000000000000000000000000000000000007777;
    uint256 internal constant VALIDATORS_SLOT = 2;
    uint256 internal constant INDEX_PLUS_ONE_SLOT = 3;

    ValidatorSet internal set;
    ValidatorSetHandler internal handler;

    function setUp() public {
        vm.etch(SET_ADDRESS, type(ValidatorSet).runtimeCode);
        set = ValidatorSet(SET_ADDRESS);
        address owner = makeAddr("owner");

        // 36 candidates: enough to reach the 32 cap, with a few left over.
        address[] memory pool = new address[](36);
        for (uint256 i = 0; i < pool.length; ++i) {
            pool[i] = makeAddr(string.concat("validator", vm.toString(i + 1)));
        }

        // Genesis-style seed: owner and the first four validators written straight to storage.
        vm.store(SET_ADDRESS, bytes32(0), bytes32(uint256(uint160(owner))));
        vm.store(SET_ADDRESS, bytes32(VALIDATORS_SLOT), bytes32(uint256(4)));
        uint256 base = uint256(keccak256(abi.encode(VALIDATORS_SLOT)));
        for (uint256 i = 0; i < 4; ++i) {
            vm.store(SET_ADDRESS, bytes32(base + i), bytes32(uint256(uint160(pool[i]))));
            vm.store(SET_ADDRESS, keccak256(abi.encode(pool[i], INDEX_PLUS_ONE_SLOT)), bytes32(i + 1));
        }

        handler = new ValidatorSetHandler(set, owner, pool);
        targetContract(address(handler));
    }

    function invariant_lengthWithinBounds() public view {
        uint256 n = set.getValidators().length;
        assertGe(n, set.MIN_VALIDATORS());
        assertLe(n, set.MAX_VALIDATORS());
        assertEq(n, set.validatorCount());
    }

    function invariant_noZeroAddressAndNoDuplicates() public view {
        address[] memory vs = set.getValidators();
        for (uint256 i = 0; i < vs.length; ++i) {
            assertTrue(vs[i] != address(0), "zero address in set");
            for (uint256 j = i + 1; j < vs.length; ++j) {
                assertTrue(vs[i] != vs[j], "duplicate validator");
            }
        }
    }

    /// @dev Both directions: every array entry's slot points back at it, and every pool address
    ///      not in the array has a zero slot (so removals clear their slot).
    function invariant_indexPlusOneAgreesWithArray() public view {
        address[] memory vs = set.getValidators();
        for (uint256 i = 0; i < vs.length; ++i) {
            assertEq(_storedIndexPlusOne(vs[i]), i + 1, "slot does not point at array position");
        }
        uint256 n = handler.poolLength();
        for (uint256 k = 0; k < n; ++k) {
            address a = handler.pool(k);
            uint256 stored = _storedIndexPlusOne(a);
            assertEq(set.isValidator(a), stored != 0);
            if (stored != 0) {
                assertLe(stored, vs.length, "slot points past the end");
                assertEq(vs[stored - 1], a, "slot points at another validator");
            }
        }
    }

    /// @dev Calls getValidators() the way Besu's simulator does: a plain call that must succeed
    ///      and decode, with no special privileges.
    function invariant_getValidatorsNeverReverts() public {
        vm.prank(makeAddr("besu simulator"));
        (bool ok, bytes memory ret) = address(set).staticcall(abi.encodeCall(ValidatorSet.getValidators, ()));
        assertTrue(ok, "getValidators reverted");
        address[] memory vs = abi.decode(ret, (address[]));
        assertGe(vs.length, set.MIN_VALIDATORS());
    }

    function invariant_onlyOwnerChangesState() public view {
        assertFalse(handler.unauthorizedChange(), "a non-owner changed state");
        assertEq(set.owner(), handler.ghostOwner(), "owner changed outside acceptOwnership");
        assertEq(set.pendingOwner(), handler.ghostPending());
        assertTrue(set.owner() != address(0), "owner became zero");
    }

    function _storedIndexPlusOne(address v) internal view returns (uint256) {
        return uint256(vm.load(address(set), keccak256(abi.encode(v, INDEX_PLUS_ONE_SLOT))));
    }
}
