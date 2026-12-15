// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IPlasmaVault} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {HyperCoreHypeBridgeAdapter} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeAdapter.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreTestHelper} from "./HyperCoreTestHelper.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockWrappedHype} from "./mocks/MockWrappedHype.sol";

/// @dev Vault stand-in with a replaceable authority: the adapter only needs `authority()` from it
contract HypeRescueTestVault {
    address public authority;

    constructor(address authority_) {
        authority = authority_;
    }

    function setAuthority(address authority_) external {
        authority = authority_;
    }
}

/// @dev Plain ERC-20 for the rescue of a foreign token
contract HypeRescueMockToken is ERC20 {
    constructor() ERC20("Rescue token", "RSC") {}

    function mint(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }
}

/// @dev ERC-20 whose `transfer` returns no value (like USDT)
contract HypeRescueNoReturnToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to_, uint256 amount_) external {
        balanceOf[to_] += amount_;
    }

    function transfer(address to_, uint256 amount_) external {
        balanceOf[msg.sender] -= amount_;
        balanceOf[to_] += amount_;
    }
}

/// @dev ERC-20 whose `transfer` returns `false` without moving anything
contract HypeRescueFalseToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to_, uint256 amount_) external {
        balanceOf[to_] += amount_;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

/// @dev ERC-20 whose `transfer` calls the adapter back once, with every function an attacker could want, and records
///      the outcome of each call
contract HypeRescueReentrantToken {
    struct Attempt {
        bool ok;
        bytes data;
    }

    mapping(address => uint256) public balanceOf;
    address public target;
    bool private _inside;
    Attempt[] private _attempts;

    function mint(address to_, uint256 amount_) external {
        balanceOf[to_] += amount_;
    }

    function arm(address target_) external {
        target = target_;
    }

    function attemptsLength() external view returns (uint256) {
        return _attempts.length;
    }

    function attemptAt(uint256 index_) external view returns (bool ok_, bytes memory data_) {
        Attempt storage attempt = _attempts[index_];
        return (attempt.ok, attempt.data);
    }

    function transfer(address to_, uint256 amount_) external returns (bool) {
        balanceOf[msg.sender] -= amount_;
        balanceOf[to_] += amount_;

        if (target != address(0) && !_inside) {
            _inside = true;
            IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(target);
            _call(abi.encodeCall(adapter.rescueToVault, (address(this))));
            _call(abi.encodeCall(adapter.rescueCoreToVault, (150, 1)));
            _call(abi.encodeCall(adapter.requestRescue, ()));
            _call(abi.encodeCall(adapter.cancelRescue, ()));
            _call(abi.encodeCall(adapter.finalize, ()));
            _call(abi.encodeCall(adapter.abandon, ()));
            _call(abi.encodeCall(adapter.sweepToVault, ()));
            _call(abi.encodeCall(adapter.startToCore, (5_000_000)));
            _call(abi.encodeCall(adapter.releaseTransit, ()));
            _inside = false;
        }
        return true;
    }

    function _call(bytes memory data_) private {
        (bool ok, bytes memory ret) = target.call(data_);
        _attempts.push(Attempt({ok: ok, data: ret}));
    }
}

/// @title HyperCoreHypeBridgeAdapterRescueTest
/// @notice Unit tests of the owner rescue of the HYPE bridge adapter on mocks: the mock precompiles play HyperCore
///         (balances are set by the test), the mock CoreWriter records the raw actions, the access manager is the
///         real one and the vault stand-in lets the test replace the authority.
/// @dev Notation. `a` is the transfer amount in HyperCore units (8 decimals), `aEvm = a * 1e10` the same in wei, `B`
///      the HyperCore baseline taken at the start of a transfer.
contract HyperCoreHypeBridgeAdapterRescueTest is Test {
    uint64 internal constant HYPE_INDEX = 150;
    uint64 internal constant MIN = 1_000_000;
    uint64 internal constant A = 5_000_000;
    uint256 internal constant A_WEI = uint256(A) * 1e10;
    uint256 internal constant DELAY = 7 days;
    address internal constant SPOT_BALANCE_PRECOMPILE = address(0x801);
    address internal constant L1_BLOCK_PRECOMPILE = address(0x809);

    IporFusionAccessManager internal accessManager;
    HypeRescueTestVault internal vault;
    HyperCoreHypeBridgeAdapter internal adapter;
    MockWrappedHype internal whype;
    HyperCoreMockState internal core;
    MockCoreWriter internal writer;

    address internal owner = makeAddr("owner");
    address internal owner2 = makeAddr("owner2");
    address internal delayedOwner = makeAddr("delayedOwner");
    address internal formerOwner = makeAddr("formerOwner");
    address internal futureOwner = makeAddr("futureOwner");
    address internal operator = makeAddr("operator");
    address internal atomist = makeAddr("atomist");
    address internal guardian = makeAddr("guardian");
    address internal stranger = makeAddr("stranger");
    address internal donor = makeAddr("donor");

    function setUp() public {
        vm.warp(1_000_000);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        writer = HyperCoreTestHelper.etchCoreWriter(vm);
        core.setL1BlockNumber(100);

        whype = new MockWrappedHype();

        accessManager = new IporFusionAccessManager(address(this), 0);
        vault = new HypeRescueTestVault(address(accessManager));

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        accessManager.setTargetFunctionRole(address(vault), selectors, Roles.ALPHA_ROLE);
        accessManager.grantRole(Roles.ALPHA_ROLE, operator, 0);
        accessManager.grantRole(Roles.ATOMIST_ROLE, atomist, 0);
        accessManager.grantRole(Roles.GUARDIAN_ROLE, guardian, 0);
        accessManager.grantRole(Roles.OWNER_ROLE, owner, 0);
        accessManager.grantRole(Roles.OWNER_ROLE, owner2, 0);
        accessManager.grantRole(Roles.OWNER_ROLE, delayedOwner, 1 hours);
        accessManager.grantRole(Roles.OWNER_ROLE, formerOwner, 0);
        accessManager.revokeRole(Roles.OWNER_ROLE, formerOwner);

        adapter = new HyperCoreHypeBridgeAdapter(address(vault), address(whype), HYPE_INDEX);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Access: the four state-changing functions against every kind of caller
    // ---------------------------------------------------------------------------------------------------------------

    function test_access_requestRescue_ownersOnly() public {
        _makeFutureOwner();
        address[10] memory callers = [
            owner,
            owner2,
            delayedOwner,
            operator,
            atomist,
            guardian,
            address(vault),
            stranger,
            formerOwner,
            futureOwner
        ];
        for (uint256 i; i < callers.length; ++i) {
            _freshAdapter();
            if (i < 3) {
                uint64 expectedAt = uint64(block.timestamp + DELAY);
                vm.expectEmit(true, true, true, true, address(adapter));
                emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequested(callers[i], expectedAt);
                vm.prank(callers[i]);
                adapter.requestRescue();
                IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
                assertEq(state.requestedBy, callers[i]);
                assertEq(state.executableAt, expectedAt);
            } else {
                vm.prank(callers[i]);
                vm.expectRevert(_notOwner(callers[i]));
                adapter.requestRescue();
                _assertNoRequest();
            }
        }
    }

    function test_access_cancelRescue_ownersAndGuardiansOnly() public {
        _makeFutureOwner();
        address[10] memory callers = [
            owner,
            owner2,
            delayedOwner,
            guardian,
            operator,
            atomist,
            address(vault),
            stranger,
            formerOwner,
            futureOwner
        ];
        for (uint256 i; i < callers.length; ++i) {
            _freshAdapter();
            _request(owner);
            if (i < 4) {
                vm.expectEmit(true, true, true, true, address(adapter));
                emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueCancelled(callers[i], owner);
                vm.prank(callers[i]);
                adapter.cancelRescue();
                _assertNoRequest();
            } else {
                vm.prank(callers[i]);
                vm.expectRevert(_notOwnerOrGuardian(callers[i]));
                adapter.cancelRescue();
                assertEq(adapter.getRescueState().requestedBy, owner, "the request stays");
            }
        }
    }

    function test_access_rescueFunctions_onlyTheRequesterWhileOwner() public {
        _makeFutureOwner();
        address[10] memory callers = [
            owner,
            owner2,
            delayedOwner,
            operator,
            atomist,
            guardian,
            address(vault),
            stranger,
            formerOwner,
            futureOwner
        ];
        for (uint256 round; round < 2; ++round) {
            for (uint256 i; i < callers.length; ++i) {
                _freshAdapter();
                _request(owner);
                vm.warp(block.timestamp + DELAY);
                vm.deal(address(adapter), 1 ether);
                bytes memory data = round == 0
                    ? abi.encodeCall(adapter.rescueToVault, (address(whype)))
                    : abi.encodeCall(adapter.rescueCoreToVault, (HYPE_INDEX, A));
                uint256 actionsBefore = writer.actionsLength();

                if (i == 0) {
                    vm.prank(callers[i]);
                    (bool ok, ) = address(adapter).call(data);
                    assertTrue(ok, "the requester executes");
                } else if (i < 3) {
                    // an owner that is not the requester
                    vm.prank(callers[i]);
                    vm.expectRevert(_notRequester(callers[i], owner));
                    (bool ok, ) = address(adapter).call(data);
                    assertTrue(ok, "the expected revert was consumed by the cheatcode");
                    assertEq(address(adapter).balance, 1 ether);
                    assertEq(writer.actionsLength(), actionsBefore);
                } else {
                    vm.prank(callers[i]);
                    vm.expectRevert(_notOwner(callers[i]));
                    (bool ok, ) = address(adapter).call(data);
                    assertTrue(ok, "the expected revert was consumed by the cheatcode");
                    assertEq(address(adapter).balance, 1 ether);
                    assertEq(writer.actionsLength(), actionsBefore);
                }
            }
        }
    }

    function test_access_ownerWithAnExecutionDelayOnTheRoleStillRescues() public {
        // the adapter checks membership only: the 1 hour execution delay of the role does not apply
        (bool isMember, uint32 delay) = accessManager.hasRole(Roles.OWNER_ROLE, delayedOwner);
        assertTrue(isMember);
        assertEq(delay, 1 hours);

        _request(delayedOwner);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);

        vm.prank(delayedOwner);
        adapter.rescueToVault(address(whype));
        vm.prank(delayedOwner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        assertEq(whype.balanceOf(address(vault)), 1 ether);
        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
    }

    function test_access_precedence_ownerThenRequestThenRequesterThenDelay() public {
        // not an owner wins over a missing request
        vm.prank(stranger);
        vm.expectRevert(_notOwner(stranger));
        adapter.rescueToVault(address(whype));
        vm.prank(stranger);
        vm.expectRevert(_notOwner(stranger));
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        // an owner without a request
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        // a request, another owner: the requester check comes before the delay
        uint64 executableAt = _request(owner);
        vm.prank(owner2);
        vm.expectRevert(_notRequester(owner2, owner));
        adapter.rescueToVault(address(whype));

        // the requester too early
        vm.prank(owner);
        vm.expectRevert(_tooEarly(executableAt));
        adapter.rescueToVault(address(whype));

        // the delay before the zero amount: nothing is checked about the amount while too early
        vm.prank(owner);
        vm.expectRevert(_tooEarly(executableAt));
        adapter.rescueCoreToVault(HYPE_INDEX, 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Time boundaries
    // ---------------------------------------------------------------------------------------------------------------

    function test_delay_isASevenDayConstantAndTheRequestStoresRequesterAndDeadline() public {
        assertEq(adapter.RESCUE_DELAY_SECONDS(), 604_800);
        assertEq(adapter.RESCUE_DELAY_SECONDS(), DELAY);

        uint256 t0 = block.timestamp;
        uint64 executableAt = _request(owner);
        assertEq(executableAt, t0 + 604_800);
        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, owner);
        assertFalse(state.retired);
    }

    function test_delay_boundaries_oneSecondBeforeExactlyAndOneSecondAfter() public {
        uint256[3] memory offsets = [DELAY - 1, DELAY, DELAY + 1];
        for (uint256 i; i < offsets.length; ++i) {
            _freshAdapter();
            uint256 t0 = block.timestamp;
            _request(owner);
            vm.deal(address(adapter), 1 ether);
            vm.warp(t0 + offsets[i]);

            if (i == 0) {
                vm.prank(owner);
                vm.expectRevert(_tooEarly(t0 + DELAY));
                adapter.rescueToVault(address(whype));
                vm.prank(owner);
                vm.expectRevert(_tooEarly(t0 + DELAY));
                adapter.rescueCoreToVault(HYPE_INDEX, A);
                assertEq(address(adapter).balance, 1 ether, "nothing moved");
                assertEq(writer.actionsLength(), 0, "no action sent");
                assertFalse(adapter.getRescueState().retired);
            } else {
                uint256 vaultBefore = whype.balanceOf(address(vault));
                uint256 actionsBefore = writer.actionsLength();
                vm.prank(owner);
                adapter.rescueToVault(address(whype));
                vm.prank(owner);
                adapter.rescueCoreToVault(HYPE_INDEX, A);
                assertEq(whype.balanceOf(address(vault)), vaultBefore + 1 ether);
                assertEq(writer.actionsLength(), actionsBefore + 1);
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Cancel
    // ---------------------------------------------------------------------------------------------------------------

    function test_cancel_byTheOwnerByAnotherOwnerAndByAGuardian() public {
        address[3] memory cancellers = [owner, owner2, guardian];
        for (uint256 i; i < cancellers.length; ++i) {
            _freshAdapter();
            _request(owner);
            vm.expectEmit(true, true, true, true, address(adapter));
            emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueCancelled(cancellers[i], owner);
            vm.prank(cancellers[i]);
            adapter.cancelRescue();
            _assertNoRequest();
        }
    }

    function test_cancel_removesTheAuthorityToRescue() public {
        _request(owner);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);

        vm.prank(guardian);
        adapter.cancelRescue();

        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        assertEq(address(adapter).balance, 1 ether);
        assertEq(writer.actionsLength(), 0);
    }

    function test_cancel_withoutARequestReverts() public {
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.cancelRescue();
        vm.prank(guardian);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.cancelRescue();
        // the caller check comes first
        vm.prank(stranger);
        vm.expectRevert(_notOwnerOrGuardian(stranger));
        adapter.cancelRescue();

        // a second cancel after a real one
        _request(owner);
        vm.prank(owner);
        adapter.cancelRescue();
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.cancelRescue();
    }

    function test_cancel_aNewRequestCountsTheFullSevenDaysFromItsOwnTime() public {
        uint256 t0 = block.timestamp;
        _request(owner);
        vm.warp(t0 + 3 days);
        vm.prank(owner);
        adapter.cancelRescue();

        uint64 secondDeadline = _request(owner);
        assertEq(secondDeadline, t0 + 3 days + DELAY);

        vm.deal(address(adapter), 1 ether);
        // the first request would have been executable here
        vm.warp(t0 + DELAY);
        vm.prank(owner);
        vm.expectRevert(_tooEarly(t0 + 3 days + DELAY));
        adapter.rescueToVault(address(whype));

        vm.warp(t0 + 3 days + DELAY);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Repeats
    // ---------------------------------------------------------------------------------------------------------------

    function test_repeat_aSecondRequestWhileTheFirstIsAliveRevertsAndKeepsTheDeadline() public {
        uint256 t0 = block.timestamp;
        uint64 executableAt = _request(owner);
        vm.warp(t0 + 2 days);

        vm.prank(owner);
        vm.expectRevert(_alreadyRequested(owner, executableAt));
        adapter.requestRescue();
        // another owner cannot replace a request whose requester is still an owner
        vm.prank(owner2);
        vm.expectRevert(_alreadyRequested(owner, executableAt));
        adapter.requestRescue();

        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, owner);
        assertEq(state.executableAt, executableAt);

        // even when the request is past its deadline it stays
        vm.warp(t0 + 30 days);
        vm.prank(owner);
        vm.expectRevert(_alreadyRequested(owner, executableAt));
        adapter.requestRescue();
    }

    function test_repeat_manyRescuesOnOneRequest() public {
        uint64 executableAt = _request(owner);
        vm.warp(block.timestamp + DELAY);

        for (uint256 i; i < 3; ++i) {
            vm.deal(address(adapter), (i + 1) * 1 ether);
            vm.prank(owner);
            adapter.rescueToVault(address(whype));
            vm.prank(owner);
            adapter.rescueCoreToVault(HYPE_INDEX, A + uint64(i));
        }

        // 1 + 2 + 3 ether
        assertEq(whype.balanceOf(address(vault)), 6 ether);
        assertEq(writer.actionsLength(), 3);
        for (uint256 i; i < 3; ++i) {
            _assertSpotSend(i, address(vault), HYPE_INDEX, A + uint64(i));
        }
        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, owner, "the request is not consumed");
        assertEq(state.executableAt, executableAt);
    }

    function test_repeat_zeroBalanceRevertsAndANewInflowPasses() public {
        _ready();

        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector);
        adapter.rescueToVault(address(whype));

        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 1 ether);

        // everything is gone: the same call reverts again
        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector);
        adapter.rescueToVault(address(whype));

        _deliverWhypeToAdapter(2 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 3 ether);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Owner and authority change
    // ---------------------------------------------------------------------------------------------------------------

    function test_ownerChange_aRequesterWithoutTheRoleIsRefusedAndAnotherOwnerIsNotTheRequester() public {
        uint64 executableAt = _request(owner);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);
        accessManager.revokeRole(Roles.OWNER_ROLE, owner);

        vm.prank(owner);
        vm.expectRevert(_notOwner(owner));
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        vm.expectRevert(_notOwner(owner));
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        vm.prank(owner2);
        vm.expectRevert(_notRequester(owner2, owner));
        adapter.rescueToVault(address(whype));
        vm.prank(owner2);
        vm.expectRevert(_notRequester(owner2, owner));
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        // the dead request still closes the bridge
        vm.prank(address(vault));
        vm.expectRevert(_requestOpen(executableAt));
        adapter.startToEvm(A);
        assertFalse(adapter.isIdle());
        assertEq(address(adapter).balance, 1 ether);
    }

    function test_ownerChange_aNewOwnerReplacesADeadRequestWithAFullDelay() public {
        _request(owner);
        vm.warp(block.timestamp + 4 days);
        accessManager.revokeRole(Roles.OWNER_ROLE, owner);

        uint64 expectedAt = uint64(block.timestamp + DELAY);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequested(owner2, expectedAt);
        vm.prank(owner2);
        adapter.requestRescue();

        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, owner2);
        assertEq(state.executableAt, expectedAt);

        // the former requester gets the role back: it is not the requester any more
        accessManager.grantRole(Roles.OWNER_ROLE, owner, 0);
        vm.warp(expectedAt);
        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        vm.expectRevert(_notRequester(owner, owner2));
        adapter.rescueToVault(address(whype));
        vm.prank(owner2);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    function test_ownerChange_aNewOwnerCancelsADeadRequestAndTheBridgeReopens() public {
        _request(owner);
        accessManager.revokeRole(Roles.OWNER_ROLE, owner);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueCancelled(owner2, owner);
        vm.prank(owner2);
        adapter.cancelRescue();

        _assertNoRequest();
        assertTrue(adapter.isIdle());
        _setCore(0);
        _startToEvm(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
    }

    function test_ownerChange_revokeAndRegrantOfTheSameAddressRevivesTheRequestWithItsOriginalDeadline() public {
        uint256 t0 = block.timestamp;
        uint64 executableAt = _request(owner);
        accessManager.revokeRole(Roles.OWNER_ROLE, owner);

        // while the role is gone the request is dead: another owner may replace it, but nobody does here
        vm.warp(t0 + 3 days);
        accessManager.grantRole(Roles.OWNER_ROLE, owner, 0);

        // alive again: a second request is refused and the deadline is the original one
        vm.prank(owner2);
        vm.expectRevert(_alreadyRequested(owner, executableAt));
        adapter.requestRescue();

        vm.deal(address(adapter), 1 ether);
        vm.warp(t0 + DELAY - 1);
        vm.prank(owner);
        vm.expectRevert(_tooEarly(executableAt));
        adapter.rescueToVault(address(whype));
        vm.warp(t0 + DELAY);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    function test_ownerChange_aChangeOfTheVaultAuthorityMovesTheRoleQuestionToTheNewManager() public {
        address owner3 = makeAddr("owner3");
        IporFusionAccessManager second = new IporFusionAccessManager(address(this), 0);
        second.grantRole(Roles.OWNER_ROLE, owner3, 0);

        uint64 executableAt = _request(owner);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);

        vault.setAuthority(address(second));

        // the old owner and the old guardian have no rights in the new manager
        vm.prank(owner);
        vm.expectRevert(_notOwner(owner));
        adapter.requestRescue();
        vm.prank(owner);
        vm.expectRevert(_notOwner(owner));
        adapter.rescueToVault(address(whype));
        vm.prank(guardian);
        vm.expectRevert(_notOwnerOrGuardian(guardian));
        adapter.cancelRescue();

        // the old request is dead, the new owner replaces it with a full delay
        uint64 newDeadline = uint64(block.timestamp + DELAY);
        vm.prank(owner3);
        adapter.requestRescue();
        assertEq(adapter.getRescueState().requestedBy, owner3);
        assertEq(adapter.getRescueState().executableAt, newDeadline);
        vm.prank(owner3);
        vm.expectRevert(_tooEarly(newDeadline));
        adapter.rescueToVault(address(whype));

        // back to the first manager: its request was replaced, so the old owner is not the requester
        vault.setAuthority(address(accessManager));
        vm.prank(owner);
        vm.expectRevert(_notRequester(owner, owner3));
        adapter.rescueToVault(address(whype));
        vm.prank(owner3);
        vm.expectRevert(_notOwner(owner3));
        adapter.rescueToVault(address(whype));
        assertTrue(executableAt < newDeadline);
    }

    function test_ownerChange_anOwnerOfTheNewManagerRevivesTheOldRequestWithItsDeadline() public {
        IporFusionAccessManager second = new IporFusionAccessManager(address(this), 0);
        second.grantRole(Roles.OWNER_ROLE, owner, 0);

        uint64 executableAt = _request(owner);
        vault.setAuthority(address(second));

        // `owner` is an owner in the new manager as well: the same request is alive there
        vm.prank(owner2);
        vm.expectRevert(_notOwner(owner2));
        adapter.requestRescue();
        vm.prank(owner);
        vm.expectRevert(_alreadyRequested(owner, executableAt));
        adapter.requestRescue();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // EVM assets
    // ---------------------------------------------------------------------------------------------------------------

    function test_rescueEvm_nativeOnlyLeavesAsWhypeAndNeverAsNative() public {
        _ready();
        vm.deal(address(adapter), 3 ether);
        uint256 vaultNativeBefore = address(vault).balance;
        uint256 ownerNativeBefore = owner.balance;

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault(address(whype), 3 ether, 3 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));

        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(whype.balanceOf(address(vault)), 3 ether);
        assertEq(address(vault).balance, vaultNativeBefore, "the vault receives no native HYPE");
        assertEq(owner.balance, ownerNativeBefore);
        assertEq(whype.balanceOf(owner), 0);
    }

    function test_rescueEvm_whypeOnly() public {
        _ready();
        _deliverWhypeToAdapter(2 ether);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault(address(whype), 0, 2 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));

        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(whype.balanceOf(address(vault)), 2 ether);
    }

    function test_rescueEvm_nativeAndWhypeTogetherLeaveTheExactSumAsWhype() public {
        _ready();
        _deliverWhypeToAdapter(2 ether);
        vm.deal(address(adapter), 1 ether + 7);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault(
            address(whype),
            1 ether + 7,
            3 ether + 7
        );
        vm.prank(owner);
        adapter.rescueToVault(address(whype));

        assertEq(address(adapter).balance, 0, "no native HYPE is left");
        assertEq(whype.balanceOf(address(adapter)), 0, "no WHYPE is left");
        assertEq(whype.balanceOf(address(vault)), 3 ether + 7, "exactly the sum");
        assertEq(address(whype).balance, 3 ether + 7, "the native HYPE sits in the wrapper");
    }

    function test_rescueEvm_aForeignTokenLeavesAloneAndTheNativeBalanceStays() public {
        _ready();
        HypeRescueMockToken token = new HypeRescueMockToken();
        token.mint(address(adapter), 123);
        vm.deal(address(adapter), 1 ether);
        _deliverWhypeToAdapter(1 ether);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault(address(token), 0, 123);
        vm.prank(owner);
        adapter.rescueToVault(address(token));

        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.balanceOf(address(vault)), 123);
        assertEq(token.balanceOf(owner), 0);
        assertEq(address(adapter).balance, 1 ether, "native HYPE is wrapped only when WHYPE is rescued");
        assertEq(whype.balanceOf(address(adapter)), 1 ether, "WHYPE stays");
        assertEq(whype.balanceOf(address(vault)), 0);
    }

    function test_rescueEvm_aTokenWithoutAReturnValue() public {
        _ready();
        HypeRescueNoReturnToken token = new HypeRescueNoReturnToken();
        token.mint(address(adapter), 5_000);

        vm.prank(owner);
        adapter.rescueToVault(address(token));

        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.balanceOf(address(vault)), 5_000);
    }

    function test_rescueEvm_zeroBalanceOfAForeignTokenRevertsAndWrapsNothing() public {
        _ready();
        HypeRescueMockToken token = new HypeRescueMockToken();
        vm.deal(address(adapter), 1 ether);

        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector);
        adapter.rescueToVault(address(token));
        assertEq(address(adapter).balance, 1 ether);
        assertEq(whype.balanceOf(address(adapter)), 0);

        // a failing token call reverts with no data: no code, a contract without `balanceOf`
        vm.prank(owner);
        vm.expectRevert(bytes(""));
        adapter.rescueToVault(address(0));
        vm.prank(owner);
        vm.expectRevert(bytes(""));
        adapter.rescueToVault(stranger);
        vm.prank(owner);
        vm.expectRevert(bytes(""));
        adapter.rescueToVault(address(vault));
        assertEq(address(adapter).balance, 1 ether);
    }

    function test_rescueEvm_aTokenWhoseTransferReturnsFalseRevertsAndNothingMoves() public {
        _ready();
        HypeRescueFalseToken token = new HypeRescueFalseToken();
        token.mint(address(adapter), 777);
        vm.deal(address(adapter), 1 ether);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token)));
        adapter.rescueToVault(address(token));

        assertEq(token.balanceOf(address(adapter)), 777, "the token stays");
        assertEq(token.balanceOf(address(vault)), 0);
        assertEq(address(adapter).balance, 1 ether, "the native balance is not wrapped for a foreign token");
        assertEq(whype.balanceOf(address(vault)), 0);
        assertEq(adapter.getRescueState().requestedBy, owner, "the request is untouched");
    }

    function test_repeat_aLiveRequesterWithAnExecutionDelayOnTheRoleBlocksASecondRequest() public {
        uint64 executableAt = _request(delayedOwner);
        vm.warp(block.timestamp + 2 days);

        vm.prank(owner2);
        vm.expectRevert(_alreadyRequested(delayedOwner, executableAt));
        adapter.requestRescue();
        vm.prank(owner);
        vm.expectRevert(_alreadyRequested(delayedOwner, executableAt));
        adapter.requestRescue();

        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, delayedOwner);
        assertEq(state.executableAt, executableAt);
        assertFalse(state.retired);
    }

    /// @dev Characterisation: rescuing the baseline surplus `E` as WHYPE before the delivery arrives leaves the
    ///      transfer toward HyperEVM open for good, until a native top-up of `E` is made
    function test_stranded_toEvmSubmitted_rescueOfTheBaselineSurplusBeforeTheDeliveryNeedsATopUp() public {
        uint256 surplus = 1 ether;
        _toEvmSubmitted(0, surplus, A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        assertEq(adapter.getTransfer().evmBaseline, surplus);
        uint256 deliveredBefore = adapter.balanceOf(address(vault));

        // an owner rescues the WHYPE while only the surplus is on the adapter, then cancels
        _ready();
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), surplus);
        assertEq(address(adapter).balance, 0);
        vm.prank(owner);
        adapter.cancelRescue();

        // the whole delivery arrives, and it is not enough: the rule wants the baseline plus aEvm
        vm.deal(address(adapter), A_WEI);
        IHyperCoreHypeBridgeAdapter.Phase phase = IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted;
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        assertFalse(adapter.isIdle());
        // the delivery is on the adapter: `abandon()` compares the native balance with the amount alone, not with
        // the baseline plus the amount, so the rescued surplus does not make the delivery look missing
        vm.warp(block.timestamp + 10 days);
        assertTrue(adapter.isTransferInTransit(), "the amount still counts as in transit");
        vm.prank(operator);
        vm.expectRevert(_abandonDeliveryArrived(A_WEI, A_WEI));
        adapter.abandon();
        vm.prank(address(vault));
        vm.expectRevert(_busy(phase));
        adapter.startToEvm(MIN);
        assertEq(adapter.balanceOf(address(vault)), deliveredBefore);

        // a top-up of exactly the baseline surplus lets one finalize pay exactly aEvm; one wei less does not
        vm.deal(address(adapter), A_WEI + surplus - 1);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        vm.deal(address(adapter), A_WEI + surplus);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        uint256 vaultWhype = whype.balanceOf(address(vault));
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(whype.balanceOf(address(vault)), vaultWhype + A_WEI);
        assertEq(address(adapter).balance, surplus, "the surplus stays on the adapter");
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        assertEq(adapter.balanceOf(address(vault)), deliveredBefore + A_WEI, "counted once");
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        adapter.finalize();
    }

    function test_rescueEvm_theVaultIsTheOnlyDestination() public {
        _ready();
        HypeRescueMockToken token = new HypeRescueMockToken();
        token.mint(address(adapter), 10);
        _deliverWhypeToAdapter(1 ether);
        vm.deal(address(adapter), 2 ether);

        uint256[3] memory callerWhype = [whype.balanceOf(owner), whype.balanceOf(operator), whype.balanceOf(guardian)];
        vm.prank(owner);
        adapter.rescueToVault(address(token));
        vm.prank(owner);
        adapter.rescueToVault(address(whype));

        assertEq(token.balanceOf(address(vault)), 10);
        assertEq(whype.balanceOf(address(vault)), 3 ether);
        assertEq(token.balanceOf(owner), 0);
        assertEq(whype.balanceOf(owner), callerWhype[0]);
        assertEq(whype.balanceOf(operator), callerWhype[1]);
        assertEq(whype.balanceOf(guardian), callerWhype[2]);
        assertEq(owner.balance, 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Core assets: exact action bytes
    // ---------------------------------------------------------------------------------------------------------------

    function test_rescueCore_sendsExactlySpotSendToTheVaultForTheHypeIndexTheUsdcIndexAndAnyIndex() public {
        _ready();
        uint64[4] memory indices = [HYPE_INDEX, 0, 7, type(uint64).max];
        uint64[4] memory amounts = [A, 123, 1, type(uint64).max];

        for (uint256 i; i < indices.length; ++i) {
            vm.prank(owner);
            adapter.rescueCoreToVault(indices[i], amounts[i]);
            _assertSpotSend(i, address(vault), indices[i], amounts[i]);
        }
        assertEq(writer.actionsLength(), 4);
    }

    function test_rescueCore_zeroAmountRevertsBeforeAnythingIsSentOrRetired() public {
        _ready();

        vm.prank(owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector);
        adapter.rescueCoreToVault(HYPE_INDEX, 0);

        assertEq(writer.actionsLength(), 0);
        assertFalse(adapter.getRescueState().retired, "a refused rescue does not retire the adapter");
    }

    function test_rescueCore_eventOrderIsRetiredThenSubmittedThenTheCoreWriterAction() public {
        _ready();

        vm.recordLogs();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        Vm.Log[] memory first = vm.getRecordedLogs();

        assertEq(first.length, 3);
        assertEq(first[0].emitter, address(adapter));
        assertEq(first[0].topics[0], IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired.selector);
        assertEq(first[1].emitter, address(adapter));
        assertEq(
            first[1].topics[0],
            IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted.selector
        );
        assertEq(first[1].data, abi.encode(HYPE_INDEX, A));
        assertEq(first[2].emitter, address(writer));
        assertEq(first[2].topics[0], MockCoreWriter.ActionSent.selector);

        // the second rescue does not announce the retirement again
        vm.recordLogs();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        Vm.Log[] memory second = vm.getRecordedLogs();
        assertEq(second.length, 2);
        assertEq(
            second[0].topics[0],
            IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted.selector
        );
        assertEq(second[1].topics[0], MockCoreWriter.ActionSent.selector);
    }

    function test_rescueCore_theDestinationInTheActionIsTheVaultAndNothingOfTheCallerMoves() public {
        _ready();
        uint256 ownerNative = owner.balance;

        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        (, , bytes memory payload) = writer.decodeHeader(writer.actionAt(0));
        (address destination, , ) = abi.decode(payload, (address, uint64, uint64));
        assertEq(destination, address(vault));
        assertTrue(destination != owner);
        assertEq(owner.balance, ownerNative);
        assertEq(whype.balanceOf(owner), 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Stuck exits: the phase by function by precompile matrix, derived from the branches of the adapter, then recovery
    // ---------------------------------------------------------------------------------------------------------------

    // Awaiting credit, the credit arrived (to HyperCore and to HyperEVM alike)

    function test_stuck_toCoreAwaitingCredit_creditArrived_spotReadBroken() public {
        _awaitingCreditCreditArrivedWithBrokenSpotRead(false);
    }

    function test_stuck_toEvmAwaitingCredit_creditArrived_spotReadBroken() public {
        _awaitingCreditCreditArrivedWithBrokenSpotRead(true);
    }

    function test_stuck_toCoreAwaitingCredit_creditArrived_l1BlockReadBroken() public {
        _awaitingCreditCreditArrivedWithBrokenL1Read(false);
    }

    function test_stuck_toEvmAwaitingCredit_creditArrived_l1BlockReadBroken() public {
        _awaitingCreditCreditArrivedWithBrokenL1Read(true);
    }

    function _awaitingCreditCreditArrivedWithBrokenSpotRead(bool toEvm_) internal {
        IHyperCoreHypeBridgeAdapter.Phase phase = _buildAwaitingCreditArrived(toEvm_);
        uint256 startedAt = block.timestamp;
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);

        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.finalize();

        // before the quiet delay the time check comes first and reads nothing; after it the read fails
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(startedAt + 3600));
        adapter.abandon();
        vm.warp(startedAt + 3600);
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.abandon();

        // a transfer in these phases is never resolved, so both sweeps are refused as busy without a read
        _expectBothSweepsBusy(phase);

        _recoverAfterTheMatrix(A);
    }

    function _awaitingCreditCreditArrivedWithBrokenL1Read(bool toEvm_) internal {
        IHyperCoreHypeBridgeAdapter.Phase phase = _buildAwaitingCreditArrived(toEvm_);
        uint256 startedAt = block.timestamp;
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        // the step is chosen (the credit is visible), the submission then needs the HyperCore block number
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(L1_BLOCK_PRECOMPILE));
        adapter.finalize();

        // abandon never reads the block number: it refuses on time, then on the arrived credit
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(startedAt + 3600));
        adapter.abandon();
        vm.warp(startedAt + 3600);
        vm.prank(operator);
        vm.expectRevert(_abandonCreditArrived(A, A));
        adapter.abandon();

        _expectBothSweepsBusy(phase);

        _recoverAfterTheMatrix(A);
    }

    // ToEvmSubmitted, the native delivery arrived

    function test_stuck_toEvmSubmitted_nativeDeliveryArrived_spotReadBroken() public {
        _buildToEvmSubmittedDelivered();
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        IHyperCoreHypeBridgeAdapter.Phase phase = IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted;

        // the payout is stranded: the step is chosen only after the HyperCore balance is read
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.finalize();

        // the adapter holds the amount natively: refused before any HyperCore read
        vm.prank(operator);
        vm.expectRevert(_abandonDeliveryArrived(A_WEI, A_WEI));
        adapter.abandon();
        _expectBothSweepsBusy(phase);

        _recoverAfterTheMatrix(A);
    }

    function test_control_toEvmSubmitted_nativeDeliveryArrived_l1BlockReadBroken_finalizePaysTheVault() public {
        _buildToEvmSubmittedDelivered();
        core.setFail(L1_BLOCK_PRECOMPILE, true);
        IHyperCoreHypeBridgeAdapter.Phase phase = IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted;

        vm.prank(operator);
        vm.expectRevert(_abandonDeliveryArrived(A_WEI, A_WEI));
        adapter.abandon();
        _expectBothSweepsBusy(phase);

        // the payout needs no block number: the ordinary path works
        uint256 vaultBefore = whype.balanceOf(address(vault));
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(whype.balanceOf(address(vault)), vaultBefore + A_WEI);
        assertEq(address(adapter).balance, 0);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
    }

    // ToCoreSubmitted, the debit is not visible

    function test_stuck_toCoreSubmitted_debitNotVisible_spotReadBroken() public {
        _toCoreSubmitted(0, A);
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        IHyperCoreHypeBridgeAdapter.Phase phase = IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted;

        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.finalize();
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.sweepToVault();
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.sweepCoreToVault(A);
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(phase));
        adapter.abandon();

        _recoverAfterTheMatrix(A);
    }

    function test_stuck_toCoreSubmitted_debitNotVisible_l1BlockReadBroken() public {
        _toCoreSubmitted(0, A);
        core.setFail(L1_BLOCK_PRECOMPILE, true);
        IHyperCoreHypeBridgeAdapter.Phase phase = IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted;

        // before the retry delay the pace check refuses first and reads nothing
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(phase));
        adapter.finalize();

        // after it, the resubmission needs the block number
        vm.warp(block.timestamp + 10);
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(L1_BLOCK_PRECOMPILE));
        adapter.finalize();

        _expectBothSweepsBusy(phase);
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(phase));
        adapter.abandon();

        _recoverAfterTheMatrix(A);
    }

    // The debit is visible: ToCoreSubmitted and ToEvmPaid

    function test_stuck_toCoreSubmitted_debitVisible_spotReadBroken() public {
        _buildToCoreSubmittedDebitVisible();
        _assertEveryOrdinaryExitFailsOnSpotRead(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted);
        _recoverAfterTheMatrix(A);
    }

    function test_stuck_toEvmPaid_debitVisible_spotReadBroken() public {
        _buildToEvmPaidDebitVisible();
        _assertEveryOrdinaryExitFailsOnSpotRead(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid);
        _recoverAfterTheMatrix(A);
    }

    function test_stuck_toCoreSubmitted_debitVisible_l1BlockReadBroken_coreSweepIsStuck() public {
        _buildToCoreSubmittedDebitVisible();
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        // the resolved transfer is recorded and the sweep is chosen, then the submission needs the block number
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(L1_BLOCK_PRECOMPILE));
        adapter.sweepCoreToVault(A);
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.abandon();
        // the revert rolled the recorded completion back
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));

        _recoverAfterTheMatrix(A);
    }

    function test_stuck_toEvmPaid_debitVisible_l1BlockReadBroken_coreSweepIsStuck() public {
        _buildToEvmPaidDebitVisible();
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        vm.prank(operator);
        vm.expectRevert(_precompileFailed(L1_BLOCK_PRECOMPILE));
        adapter.sweepCoreToVault(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));

        _recoverAfterTheMatrix(A);
    }

    function test_control_toCoreSubmitted_debitVisible_l1BlockReadBroken_finalizeAndEvmSweepWork() public {
        _buildToCoreSubmittedDebitVisible();
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        // `None` needs only the balance: the completion is recorded
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();

        vm.deal(address(adapter), 1 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    function test_control_toCoreSubmitted_debitVisible_l1BlockReadBroken_evmSweepSettlesAndSweeps() public {
        _buildToCoreSubmittedDebitVisible();
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        vm.deal(address(adapter), 1 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        _assertIdleState();
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    // Idle with a reserve on HyperCore

    function test_stuck_idleWithReserve_spotReadBroken() public {
        _setCore(A);
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);

        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.abandon();
        // the sweep on the EVM side reads nothing: control
        vm.deal(address(adapter), 1 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 1 ether);
        // the Core sweep needs the balance
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.sweepCoreToVault(A);

        _recoverAfterTheMatrix(A);
    }

    function test_stuck_idleWithReserve_l1BlockReadBroken() public {
        _setCore(A);
        core.setFail(L1_BLOCK_PRECOMPILE, true);

        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        vm.deal(address(adapter), 1 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 1 ether);
        // the balance is read and fits, the submission needs the block number
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(L1_BLOCK_PRECOMPILE));
        adapter.sweepCoreToVault(A);
        _assertIdleState();

        _recoverAfterTheMatrix(A);
    }

    // Zero HyperCore reads on both rescue functions, in every phase

    function test_zeroReads_idle() public {
        _setCore(A);
        _assertRescueReadsNothing();
    }

    function test_zeroReads_toCoreAwaitingCredit() public {
        _buildAwaitingCreditArrived(false);
        _assertRescueReadsNothing();
    }

    function test_zeroReads_toEvmAwaitingCredit() public {
        _buildAwaitingCreditArrived(true);
        _assertRescueReadsNothing();
    }

    function test_zeroReads_toCoreSubmitted() public {
        _toCoreSubmitted(0, A);
        _assertRescueReadsNothing();
    }

    function test_zeroReads_toEvmSubmitted() public {
        _buildToEvmSubmittedDelivered();
        _assertRescueReadsNothing();
    }

    function test_zeroReads_toEvmPaid() public {
        _buildToEvmPaidDebitVisible();
        _assertRescueReadsNothing();
    }

    function test_zeroReads_controlTheCoreSweepReadsBothPrecompilesExactlyOnce() public {
        // proves that the zero-read expectations above can fail: a call that does read is counted
        _setCore(A);
        vm.expectCall(SPOT_BALANCE_PRECOMPILE, bytes(""), 1);
        vm.expectCall(L1_BLOCK_PRECOMPILE, bytes(""), 1);
        vm.prank(operator);
        adapter.sweepCoreToVault(A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // The bridge is closed while a request is open
    // ---------------------------------------------------------------------------------------------------------------

    function test_closed_everyStartAndSweepIsRefusedBeforeAndAfterTheDeadline() public {
        _setCore(A);
        uint64 executableAt = _request(owner);

        for (uint256 round; round < 2; ++round) {
            vm.prank(address(vault));
            vm.expectRevert(_requestOpen(executableAt));
            adapter.startToCore(A);
            vm.prank(address(vault));
            vm.expectRevert(_requestOpen(executableAt));
            adapter.startToEvm(A);
            vm.prank(operator);
            vm.expectRevert(_requestOpen(executableAt));
            adapter.sweepToVault();
            vm.prank(operator);
            vm.expectRevert(_requestOpen(executableAt));
            adapter.sweepCoreToVault(A);
            assertFalse(adapter.isIdle());
            _assertIdleState();
            vm.warp(block.timestamp + DELAY);
        }
        assertEq(writer.actionsLength(), 0);
    }

    function test_closed_theOtherChecksComeFirstAndTheRequestComesBeforeBusy() public {
        // a stranger and a below-minimum amount are reported before the request
        _request(owner);
        vm.prank(stranger);
        vm.expectRevert(_notVault(stranger));
        adapter.startToCore(A);
        vm.prank(address(vault));
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.startToEvm(MIN - 1);
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.sweepToVault();
    }

    function test_closed_anOpenRequestComesBeforeBusy() public {
        _setCore(0);
        _startToEvm(A);
        uint64 executableAt = _request(owner);

        vm.prank(address(vault));
        vm.expectRevert(_requestOpen(executableAt));
        adapter.startToCore(A);
        vm.prank(operator);
        vm.expectRevert(_requestOpen(executableAt));
        adapter.sweepToVault();

        vm.prank(owner);
        adapter.cancelRescue();
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.startToCore(A);
    }

    function test_closed_finalizeAndAbandonKeepWorkingWhileTheRequestIsOpen() public {
        // a transfer that started before the request is completed by the ordinary operator path
        _setCore(0);
        _startToCore(A);
        _request(owner);
        _setCore(A);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault));
        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
        _setCore(0);
        vm.prank(operator);
        step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
        assertFalse(adapter.isIdle(), "the open request keeps the adapter closed");

        // abandon of a transfer without a credit
        _freshAdapter();
        _setCore(0);
        _startToEvm(A);
        _request(owner);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
    }

    function test_closed_cancelWithoutACoreRescueReopensTheBridge() public {
        _setCore(0);
        _request(owner);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        adapter.cancelRescue();

        assertTrue(adapter.isIdle());
        _startToEvm(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.finalize();
    }

    function test_closed_theTransferStateIsTheSameBeforeAndAfterRequestCancelAndRescue() public {
        _toCoreSubmitted(0, A);
        bytes32 before = keccak256(abi.encode(adapter.getTransfer()));

        _request(owner);
        assertEq(keccak256(abi.encode(adapter.getTransfer())), before, "request");

        vm.deal(address(adapter), 1 ether);
        vm.warp(block.timestamp + DELAY);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        assertEq(keccak256(abi.encode(adapter.getTransfer())), before, "rescue on the EVM side");
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        assertEq(keccak256(abi.encode(adapter.getTransfer())), before, "rescue on HyperCore");
        vm.prank(owner);
        adapter.cancelRescue();
        assertEq(keccak256(abi.encode(adapter.getTransfer())), before, "cancel");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Retirement after the first Core rescue
    // ---------------------------------------------------------------------------------------------------------------

    function test_retired_theFirstCoreRescueSetsTheFlagForAnyIndex() public {
        uint64[3] memory indices = [HYPE_INDEX, 0, 7];
        for (uint256 i; i < indices.length; ++i) {
            _freshAdapter();
            _ready();
            assertFalse(adapter.getRescueState().retired);

            vm.expectEmit(true, true, true, true, address(adapter));
            emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired();
            vm.prank(owner);
            adapter.rescueCoreToVault(indices[i], A);

            assertTrue(adapter.getRescueState().retired);
            assertFalse(adapter.isIdle());
        }
    }

    function test_retired_startsAndSweepsRevertAfterCancelAfterANewRequestAndAfterAYear() public {
        _setCore(A);
        _ready();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        // with the request still open
        _assertEveryStartAndSweepIsRetired(true);

        // after the cancel
        vm.prank(owner);
        adapter.cancelRescue();
        assertTrue(adapter.getRescueState().retired, "the cancel keeps the flag");
        assertFalse(adapter.isIdle());
        _assertEveryStartAndSweepIsRetired(false);

        // after a new request and its cancel
        _request(owner);
        vm.prank(guardian);
        adapter.cancelRescue();
        _assertEveryStartAndSweepIsRetired(false);

        // a year later
        vm.warp(block.timestamp + 365 days);
        assertFalse(adapter.isIdle());
        _assertEveryStartAndSweepIsRetired(false);
        assertTrue(adapter.getRescueState().retired);
        assertEq(adapter.getRescueState().requestedBy, address(0));
    }

    function test_retired_furtherRescuesStillWorkOnANewRequest() public {
        _ready();
        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        vm.prank(owner);
        adapter.cancelRescue();

        _ready();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A + 1);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));

        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
        _assertSpotSend(1, address(vault), HYPE_INDEX, A + 1);
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    function test_retired_finalizeAndAbandonStillWork() public {
        // finalize: a transfer open at the time of the retirement is completed
        _setCore(0);
        _startToCore(A);
        _ready();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, 1);
        vm.prank(owner);
        adapter.cancelRescue();
        _setCore(A);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault));
        _setCore(0);
        vm.prank(operator);
        step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
        assertFalse(adapter.isIdle(), "retired for good");

        // abandon
        _freshAdapter();
        _setCore(0);
        _startToEvm(A);
        _ready();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, 1);
        vm.prank(owner);
        adapter.cancelRescue();
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
        assertTrue(adapter.getRescueState().retired);
    }

    function test_retired_aRescueOnTheEvmSideAloneDoesNotRetire() public {
        _setCore(0);
        _ready();
        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        adapter.cancelRescue();

        assertFalse(adapter.getRescueState().retired);
        assertTrue(adapter.isIdle());
        _startToCore(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
    }

    function test_retired_precedesTheOpenRequest() public {
        _setCore(A);
        _ready();
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        // the request is still open and the adapter is retired: the retirement is reported
        vm.prank(address(vault));
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterIsRetired.selector);
        adapter.startToCore(A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Storage slots and views
    // ---------------------------------------------------------------------------------------------------------------

    function test_storage_rescueStateSitsInSlotFourAndMatchesTheView() public {
        assertEq(vm.load(address(adapter), bytes32(uint256(4))), bytes32(0));

        uint64 executableAt = _request(owner);
        bytes32 requested = bytes32(uint256(uint160(owner)) | (uint256(executableAt) << 160));
        assertEq(vm.load(address(adapter), bytes32(uint256(4))), requested);
        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, owner);
        assertEq(state.executableAt, executableAt);
        assertFalse(state.retired);

        vm.warp(block.timestamp + DELAY);
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        assertEq(vm.load(address(adapter), bytes32(uint256(4))), bytes32(uint256(requested) | (uint256(1) << 224)));
        state = adapter.getRescueState();
        assertTrue(state.retired);

        // a cancel clears the request and keeps the flag
        vm.prank(owner);
        adapter.cancelRescue();
        assertEq(vm.load(address(adapter), bytes32(uint256(4))), bytes32(uint256(1) << 224));
        state = adapter.getRescueState();
        assertEq(state.requestedBy, address(0));
        assertEq(state.executableAt, 0);
        assertTrue(state.retired);
    }

    function test_storage_sweepMarkerSitsInSlotThreeOnlyDuringACoreSweep() public {
        assertEq(vm.load(address(adapter), bytes32(uint256(3))), bytes32(0));

        // an ordinary forward leaves the marker clear
        _toCoreSubmitted(0, A);
        assertEq(vm.load(address(adapter), bytes32(uint256(3))), bytes32(0));
        _setCore(0);
        vm.prank(operator);
        adapter.finalize();
        assertEq(vm.load(address(adapter), bytes32(uint256(3))), bytes32(0));

        // a Core sweep sets it until its completion is recorded
        _setCore(A);
        vm.prank(operator);
        adapter.sweepCoreToVault(A);
        assertEq(vm.load(address(adapter), bytes32(uint256(3))), bytes32(uint256(1)));
        _setCore(0);
        vm.prank(operator);
        adapter.finalize();
        assertEq(vm.load(address(adapter), bytes32(uint256(3))), bytes32(0));
    }

    function test_storage_deliveredCounterSitsInSlotFiveAndRescuesDoNotTouchSlotsZeroToThree() public {
        assertEq(vm.load(address(adapter), bytes32(uint256(5))), bytes32(0));

        // a payout to the vault counts
        _setCore(0);
        _startToEvm(A);
        _setCore(A);
        vm.prank(operator);
        adapter.finalize();
        _setCore(0);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        assertEq(vm.load(address(adapter), bytes32(uint256(5))), bytes32(A_WEI));
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        // an open transfer, then every rescue operation: slots 0 to 3 and 5 stay, slot 6 is empty
        _toCoreSubmitted(0, A);
        bytes32[5] memory before;
        for (uint256 i; i < 4; ++i) {
            before[i] = vm.load(address(adapter), bytes32(i));
        }
        before[4] = vm.load(address(adapter), bytes32(uint256(5)));
        assertTrue(before[0] != bytes32(0), "the transfer is in the first slots");

        _ready();
        vm.deal(address(adapter), 1 ether);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        vm.prank(owner);
        adapter.cancelRescue();

        for (uint256 i; i < 4; ++i) {
            assertEq(vm.load(address(adapter), bytes32(i)), before[i], "slot unchanged by the rescue");
        }
        assertEq(vm.load(address(adapter), bytes32(uint256(5))), before[4]);
        assertEq(vm.load(address(adapter), bytes32(uint256(6))), bytes32(0));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Reentrancy and a paused vault
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A closing step is open to anyone, so the callback of a token without roles can take it: the forward goes
    ///      to the vault, the only destination. Everything else stays refused.
    function test_reentrancy_aTokenWithoutRolesCanOnlyMoveTheOpenTransferForwardThroughItsCallback() public {
        HypeRescueReentrantToken token = new HypeRescueReentrantToken();
        token.mint(address(adapter), 1_000);
        _setCore(0);
        _startToCore(A);
        _setCore(A);
        _ready();
        IHyperCoreHypeBridgeAdapter.RescueState memory stateBefore = adapter.getRescueState();
        token.arm(address(adapter));

        vm.prank(owner);
        adapter.rescueToVault(address(token));

        assertEq(token.balanceOf(address(vault)), 1_000);
        assertEq(token.balanceOf(address(adapter)), 0);
        assertEq(token.attemptsLength(), 9);
        _assertAttempt(token, 0, _notOwner(address(token)));
        _assertAttempt(token, 1, _notOwner(address(token)));
        _assertAttempt(token, 2, _notOwner(address(token)));
        _assertAttempt(token, 3, _notOwnerOrGuardian(address(token)));
        (bool finalizeOk, bytes memory finalizeData) = token.attemptAt(4);
        assertTrue(finalizeOk, "the closing step is open to anyone");
        assertEq(
            abi.decode(finalizeData, (uint8)),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "the forward to the vault"
        );
        _assertAttempt(token, 5, _notOperator(address(token)));
        _assertAttempt(token, 6, _notOperator(address(token)));
        _assertAttempt(token, 7, _notVault(address(token)));
        _assertAttempt(token, 8, _notOwner(address(token)));

        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertEq(writer.actionsLength(), 1);
        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
        IHyperCoreHypeBridgeAdapter.RescueState memory stateAfter = adapter.getRescueState();
        assertEq(stateAfter.requestedBy, stateBefore.requestedBy);
        assertEq(stateAfter.executableAt, stateBefore.executableAt);
        assertFalse(stateAfter.retired);
    }

    /// @dev With nothing to move forward (the credit did not arrive) the same callback changes nothing.
    function test_reentrancy_aTokenWithoutRolesChangesNothingWhenThereIsNoClosingStep() public {
        HypeRescueReentrantToken token = new HypeRescueReentrantToken();
        token.mint(address(adapter), 1_000);
        _setCore(0);
        _startToCore(A);
        _ready();
        bytes32 transferBefore = keccak256(abi.encode(adapter.getTransfer()));
        token.arm(address(adapter));

        vm.prank(owner);
        adapter.rescueToVault(address(token));

        assertEq(token.attemptsLength(), 9);
        _assertAttempt(token, 4, _notOperator(address(token)));
        _assertAttempt(token, 5, _notOperator(address(token)));
        _assertAttempt(token, 6, _notOperator(address(token)));
        _assertAttempt(token, 7, _notVault(address(token)));
        _assertAttempt(token, 8, _notOwner(address(token)));
        assertEq(keccak256(abi.encode(adapter.getTransfer())), transferBefore);
        assertEq(writer.actionsLength(), 0);
    }

    function test_reentrancy_underAPublicExecuteMappingTheTokenFinalizesLikeAnyOperatorAndFundsStillGoToTheVault()
        public
    {
        _mapExecuteToPublicRole();
        HypeRescueReentrantToken token = new HypeRescueReentrantToken();
        token.mint(address(adapter), 1_000);
        _setCore(0);
        _startToCore(A);
        _setCore(A);
        uint64 executableAt = _ready();
        token.arm(address(adapter));

        vm.prank(owner);
        adapter.rescueToVault(address(token));

        // the rescue itself wrote no transfer state; the token did, through the operator right everyone has
        assertEq(token.balanceOf(address(vault)), 1_000, "funds go to the vault");
        assertEq(token.attemptsLength(), 9);
        // owner rights are not part of the operator role: the owner and guardian functions stay refused
        _assertAttempt(token, 0, _notOwner(address(token)));
        _assertAttempt(token, 1, _notOwner(address(token)));
        _assertAttempt(token, 2, _notOwner(address(token)));
        _assertAttempt(token, 3, _notOwnerOrGuardian(address(token)));
        // the token finalized the open transfer: the forward to the vault
        (bool finalizeOk, ) = token.attemptAt(4);
        assertTrue(finalizeOk, "finalize succeeds for the token as a public operator");
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertEq(writer.actionsLength(), 1);
        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
        // abandon is not allowed after the forward, the sweep and the start are closed by the open request
        _assertAttempt(token, 5, _abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        _assertAttempt(token, 6, _requestOpen(executableAt));
        _assertAttempt(token, 7, _notVault(address(token)));
        _assertAttempt(token, 8, _notOwner(address(token)));
        assertFalse(adapter.getRescueState().retired);
    }

    function test_reentrancy_underAPublicExecuteMappingTheTokenCanAbandonAnOpenTransfer() public {
        _mapExecuteToPublicRole();
        HypeRescueReentrantToken token = new HypeRescueReentrantToken();
        token.mint(address(adapter), 1_000);
        _setCore(0);
        _startToEvm(A); // no credit
        _ready(); // more than the quiet delay passes
        token.arm(address(adapter));

        vm.prank(owner);
        adapter.rescueToVault(address(token));

        assertEq(token.balanceOf(address(vault)), 1_000);
        (bool finalizeOk, ) = token.attemptAt(4);
        assertFalse(finalizeOk, "nothing to do without the credit");
        (bool abandonOk, ) = token.attemptAt(5);
        assertTrue(abandonOk, "abandon succeeds for the token as a public operator");
        _assertIdleState();
        assertEq(writer.actionsLength(), 0);
    }

    function test_pause_requestCancelAndBothRescuesWorkWhileTheVaultTargetIsClosed() public {
        accessManager.updateTargetClosed(address(vault), true);
        (bool canCall, ) = accessManager.canCall(operator, address(vault), IPlasmaVault.execute.selector);
        assertFalse(canCall, "sanity: the vault target is closed");

        _request(owner);
        vm.prank(guardian);
        adapter.cancelRescue();
        _request(owner2);
        vm.warp(block.timestamp + DELAY);
        vm.deal(address(adapter), 1 ether);

        vm.prank(owner2);
        adapter.rescueToVault(address(whype));
        vm.prank(owner2);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        assertEq(whype.balanceOf(address(vault)), 1 ether);
        _assertSpotSend(0, address(vault), HYPE_INDEX, A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Constructor guard
    // ---------------------------------------------------------------------------------------------------------------

    function test_constructor_tokenIndexZeroRevertsAndOtherIndicesPass() public {
        vm.expectRevert(abi.encodeWithSelector(_invalidTokenIndexSelector(), uint64(0)));
        new HyperCoreHypeBridgeAdapter(address(vault), address(whype), 0);

        HyperCoreHypeBridgeAdapter onMainnetIndex = new HyperCoreHypeBridgeAdapter(
            address(vault),
            address(whype),
            HYPE_INDEX
        );
        assertEq(onMainnetIndex.HYPE_TOKEN_INDEX(), HYPE_INDEX);
        HyperCoreHypeBridgeAdapter indexOne = new HyperCoreHypeBridgeAdapter(address(vault), address(whype), 1);
        assertEq(indexOne.HYPE_TOKEN_INDEX(), 1);
    }

    function test_constructor_theZeroAddressChecksComeBeforeTheIndexGuard() public {
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterZeroAddress.selector);
        new HyperCoreHypeBridgeAdapter(address(0), address(whype), 0);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterZeroAddress.selector);
        new HyperCoreHypeBridgeAdapter(address(vault), address(0), 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Matrix builders and checks
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Awaiting credit with the credit arrived: HyperCore balance `B + a` with `B = 0`
    function _buildAwaitingCreditArrived(bool toEvm_) internal returns (IHyperCoreHypeBridgeAdapter.Phase phase_) {
        _setCore(0);
        if (toEvm_) {
            _startToEvm(A);
            phase_ = IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit;
        } else {
            _startToCore(A);
            phase_ = IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit;
        }
        _setCore(A);
    }

    /// @dev `ToEvmSubmitted` with the bridge-out sent (balance still `B + a`) and the native delivery arrived
    function _buildToEvmSubmittedDelivered() internal {
        _toEvmSubmitted(0, 0, A);
        vm.deal(address(adapter), A_WEI);
    }

    /// @dev `ToCoreSubmitted` whose debit is visible (balance `B < B + a`), with a reserve `B = a` on HyperCore
    function _buildToCoreSubmittedDebitVisible() internal {
        _toCoreSubmitted(A, A);
        _setCore(A);
    }

    /// @dev `ToEvmPaid` whose debit is visible, with a reserve `B = a` on HyperCore
    function _buildToEvmPaidDebitVisible() internal {
        _toEvmSubmitted(A, 0, A);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        _setCore(A);
    }

    function _assertEveryOrdinaryExitFailsOnSpotRead(IHyperCoreHypeBridgeAdapter.Phase phase_) internal {
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.finalize();
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.sweepToVault();
        vm.prank(operator);
        vm.expectRevert(_precompileFailed(SPOT_BALANCE_PRECOMPILE));
        adapter.sweepCoreToVault(A);
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(phase_));
        adapter.abandon();
    }

    function _expectBothSweepsBusy(IHyperCoreHypeBridgeAdapter.Phase phase_) internal {
        vm.prank(operator);
        vm.expectRevert(_busy(phase_));
        adapter.sweepToVault();
        vm.prank(operator);
        vm.expectRevert(_busy(phase_));
        adapter.sweepCoreToVault(A);
    }

    /// @dev The precompiles stay as the caller left them (a broken one stays broken): the owner requests, waits and
    ///      rescues both asset kinds, and neither rescue function reads either precompile
    function _recoverAfterTheMatrix(uint64 coreAmount_) internal {
        vm.deal(address(adapter), address(adapter).balance + 1 ether);
        uint256 nativeBefore = address(adapter).balance;
        uint256 whypeBefore = whype.balanceOf(address(adapter));
        uint256 vaultBefore = whype.balanceOf(address(vault));
        uint256 actionsBefore = writer.actionsLength();
        bytes32 transferBefore = keccak256(abi.encode(adapter.getTransfer()));

        _ready();

        vm.expectCall(SPOT_BALANCE_PRECOMPILE, bytes(""), 0);
        vm.expectCall(L1_BLOCK_PRECOMPILE, bytes(""), 0);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, coreAmount_);

        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(whype.balanceOf(address(vault)), vaultBefore + nativeBefore + whypeBefore);
        assertEq(writer.actionsLength(), actionsBefore + 1);
        _assertSpotSend(actionsBefore, address(vault), HYPE_INDEX, coreAmount_);
        assertEq(keccak256(abi.encode(adapter.getTransfer())), transferBefore, "the transfer state is untouched");
        assertTrue(adapter.getRescueState().retired);
    }

    /// @dev Both HyperCore reads fail and neither is called by the two rescue functions
    function _assertRescueReadsNothing() internal {
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        core.setFail(L1_BLOCK_PRECOMPILE, true);
        vm.deal(address(adapter), 1 ether);
        uint256 vaultBefore = whype.balanceOf(address(vault));
        _ready();

        vm.expectCall(SPOT_BALANCE_PRECOMPILE, bytes(""), 0);
        vm.expectCall(L1_BLOCK_PRECOMPILE, bytes(""), 0);
        vm.prank(owner);
        adapter.rescueToVault(address(whype));
        vm.prank(owner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        assertEq(whype.balanceOf(address(vault)), vaultBefore + 1 ether);
    }

    function _assertEveryStartAndSweepIsRetired(bool requestOpen_) internal {
        requestOpen_; // the retirement is reported in both cases
        bytes memory retired = abi.encodeWithSelector(
            IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterIsRetired.selector
        );
        vm.prank(address(vault));
        vm.expectRevert(retired);
        adapter.startToCore(A);
        vm.prank(address(vault));
        vm.expectRevert(retired);
        adapter.startToEvm(A);
        vm.prank(operator);
        vm.expectRevert(retired);
        adapter.sweepToVault();
        vm.prank(operator);
        vm.expectRevert(retired);
        adapter.sweepCoreToVault(A);
    }

    function _assertAttempt(
        HypeRescueReentrantToken token_,
        uint256 index_,
        bytes memory expectedRevert_
    ) internal view {
        (bool ok, bytes memory data) = token_.attemptAt(index_);
        assertFalse(ok, "the call from the token is refused");
        assertEq(data, expectedRevert_, "refusal data");
    }

    /// @dev From now on every address is an operator: `execute` is mapped to the public role
    function _mapExecuteToPublicRole() internal {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        accessManager.setTargetFunctionRole(address(vault), selectors, Roles.PUBLIC_ROLE);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A member whose grant starts in the future: the grant delay of the role is raised (it takes effect after
    ///      the minimal setback), then the grant is made
    function _makeFutureOwner() internal {
        accessManager.setGrantDelay(Roles.OWNER_ROLE, 3650 days);
        vm.warp(block.timestamp + 5 days);
        accessManager.grantRole(Roles.OWNER_ROLE, futureOwner, 0);
        (bool isMember, ) = accessManager.hasRole(Roles.OWNER_ROLE, futureOwner);
        assertFalse(isMember, "sanity: the grant has not started");
    }

    function _request(address who_) internal returns (uint64 executableAt_) {
        vm.prank(who_);
        adapter.requestRescue();
        executableAt_ = adapter.getRescueState().executableAt;
    }

    /// @dev The owner requests and the delay passes to the second
    function _ready() internal returns (uint64 executableAt_) {
        executableAt_ = _request(owner);
        vm.warp(block.timestamp + DELAY);
    }

    function _freshAdapter() internal {
        adapter = new HyperCoreHypeBridgeAdapter(address(vault), address(whype), HYPE_INDEX);
    }

    function _setCore(uint64 total_) internal {
        core.setSpotBalance(
            address(adapter),
            HYPE_INDEX,
            HyperCoreMockState.SpotBalance({total: total_, hold: 0, entryNtl: 0})
        );
    }

    function _deliverWhypeToAdapter(uint256 amountWei_) internal {
        vm.deal(donor, amountWei_);
        vm.startPrank(donor);
        whype.deposit{value: amountWei_}();
        whype.transfer(address(adapter), amountWei_);
        vm.stopPrank();
    }

    /// @dev What the bridge fuse does for a transfer to HyperCore: moves aEvm WHYPE to the adapter, then starts
    function _startToCore(uint64 amount_) internal {
        uint256 amountWei = uint256(amount_) * 1e10;
        vm.deal(address(vault), amountWei);
        vm.startPrank(address(vault));
        whype.deposit{value: amountWei}();
        whype.transfer(address(adapter), amountWei);
        vm.stopPrank();
        vm.prank(address(vault));
        adapter.startToCore(amount_);
    }

    function _startToEvm(uint64 amount_) internal {
        vm.prank(address(vault));
        adapter.startToEvm(amount_);
    }

    /// @dev To `ToCoreSubmitted`: the credit arrived and the forward was sent. The HyperCore balance is B + a after
    function _toCoreSubmitted(uint64 reserve_, uint64 amount_) internal {
        _setCore(reserve_);
        _startToCore(amount_);
        _setCore(reserve_ + amount_);
        vm.prank(operator);
        adapter.finalize();
    }

    /// @dev To `ToEvmSubmitted`: the vault's HyperCore account sent `a` (balance B + a) and the bridge-out was sent
    function _toEvmSubmitted(uint64 reserve_, uint256 nativeSurplus_, uint64 amount_) internal {
        _setCore(reserve_);
        vm.deal(address(adapter), nativeSurplus_);
        _startToEvm(amount_);
        _setCore(reserve_ + amount_);
        vm.prank(operator);
        adapter.finalize();
    }

    function _assertSpotSend(uint256 index_, address destination_, uint64 tokenIndex_, uint64 amount_) internal view {
        assertEq(
            writer.actionAt(index_),
            abi.encodePacked(bytes1(0x01), bytes3(0x000006), abi.encode(destination_, tokenIndex_, amount_)),
            "raw action bytes"
        );
    }

    function _assertIdleState() internal view {
        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        assertEq(t.amount, 0);
        assertEq(t.coreBaseline, 0);
        assertEq(t.startedAt, 0);
        assertEq(t.evmBaseline, 0);
        assertEq(t.lastSubmittedAt, 0);
        assertEq(t.lastSubmittedL1Block, 0);
        assertEq(t.lastSubmittedAmount, 0);
        assertFalse(t.resubmitted);
    }

    function _assertNoRequest() internal view {
        IHyperCoreHypeBridgeAdapter.RescueState memory state = adapter.getRescueState();
        assertEq(state.requestedBy, address(0));
        assertEq(state.executableAt, 0);
    }

    function _notVault(address caller_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotVault.selector,
                caller_
            );
    }

    function _notOperator(address caller_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                caller_
            );
    }

    function _notOwner(address caller_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector,
                caller_
            );
    }

    function _notOwnerOrGuardian(address caller_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian.selector,
                caller_
            );
    }

    function _notRequester(address caller_, address requester_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotRescueRequester.selector,
                caller_,
                requester_
            );
    }

    function _alreadyRequested(address requester_, uint64 executableAt_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueAlreadyRequested.selector,
                requester_,
                executableAt_
            );
    }

    function _tooEarly(uint256 notBefore_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueTooEarly.selector,
                notBefore_
            );
    }

    function _requestOpen(uint64 executableAt_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequestOpen.selector,
                executableAt_
            );
    }

    function _busy(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterBusy.selector, phase_);
    }

    function _nothingToDo(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector, phase_);
    }

    function _abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonNotAllowed.selector,
                phase_
            );
    }

    function _abandonTooEarly(uint256 notBefore_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector,
                notBefore_
            );
    }

    function _abandonDeliveryArrived(uint256 balance_, uint256 amountWei_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonDeliveryArrived.selector,
                balance_,
                amountWei_
            );
    }

    function _abandonCreditArrived(uint64 balance_, uint256 threshold_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonCreditArrived.selector,
                balance_,
                threshold_
            );
    }

    function _belowMinimum(uint64 amount_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAmountBelowMinimum.selector,
                amount_,
                MIN
            );
    }

    function _precompileFailed(address precompile_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, precompile_);
    }

    function _invalidTokenIndexSelector() internal pure returns (bytes4) {
        return IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterInvalidTokenIndex.selector;
    }
}
