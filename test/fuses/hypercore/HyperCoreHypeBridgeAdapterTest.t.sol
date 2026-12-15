// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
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

/// @dev Minimal vault stand-in: the adapter only needs `authority()` and the `execute` selector from it
contract HypeBridgeAdapterTestVault {
    address public authority;

    constructor(address authority_) {
        authority = authority_;
    }
}

/// @title HyperCoreHypeBridgeAdapterTest
/// @notice Unit tests of the HYPE bridge adapter on mocks: the mock precompiles play HyperCore (balances are set by
///         the test), the mock CoreWriter records the raw actions, the access manager is the real one.
/// @dev Notation. `a` is the transfer amount in HyperCore units (8 decimals), `aEvm = a * 1e10` the same in wei, `B`
///      the HyperCore baseline taken at the start and `E` the native baseline.
contract HyperCoreHypeBridgeAdapterTest is Test {
    uint64 internal constant HYPE_INDEX = 150;
    uint64 internal constant MIN = 1_000_000;
    uint64 internal constant A = 5_000_000;
    uint256 internal constant A_WEI = uint256(A) * 1e10;
    address internal constant SYSTEM = 0x2222222222222222222222222222222222222222;
    address internal constant SPOT_BALANCE_PRECOMPILE = address(0x801);
    address internal constant L1_BLOCK_PRECOMPILE = address(0x809);

    IporFusionAccessManager internal accessManager;
    HypeBridgeAdapterTestVault internal vault;
    HyperCoreHypeBridgeAdapter internal adapter;
    MockWrappedHype internal whype;
    HyperCoreMockState internal core;
    MockCoreWriter internal writer;

    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");
    address internal delayedHolder = makeAddr("delayedHolder");
    address internal guardian = makeAddr("guardian");
    address internal donor = makeAddr("donor");

    function setUp() public {
        vm.warp(1_000_000);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        writer = HyperCoreTestHelper.etchCoreWriter(vm);
        core.setL1BlockNumber(100);

        whype = new MockWrappedHype();

        accessManager = new IporFusionAccessManager(address(this), 0);
        vault = new HypeBridgeAdapterTestVault(address(accessManager));

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        accessManager.setTargetFunctionRole(address(vault), selectors, Roles.ALPHA_ROLE);
        accessManager.grantRole(Roles.ALPHA_ROLE, operator, 0);
        accessManager.grantRole(Roles.ALPHA_ROLE, delayedHolder, 1 hours);
        accessManager.grantRole(Roles.GUARDIAN_ROLE, guardian, 0);

        adapter = new HyperCoreHypeBridgeAdapter(address(vault), address(whype), HYPE_INDEX);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------------------------------------------------

    function test_constructor_bindsImmutablesAndConstants() public view {
        assertEq(adapter.VAULT(), address(vault));
        assertEq(adapter.WHYPE(), address(whype));
        assertEq(adapter.HYPE_TOKEN_INDEX(), HYPE_INDEX);
        assertEq(adapter.RETRY_DELAY_SECONDS(), 10);
        assertEq(adapter.QUIET_DELAY_SECONDS(), 3600);
        assertTrue(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
    }

    function test_constructor_zeroVaultReverts() public {
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterZeroAddress.selector);
        new HyperCoreHypeBridgeAdapter(address(0), address(whype), HYPE_INDEX);
    }

    function test_constructor_zeroWhypeReverts() public {
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterZeroAddress.selector);
        new HyperCoreHypeBridgeAdapter(address(vault), address(0), HYPE_INDEX);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Access: every function, every caller kind
    // ---------------------------------------------------------------------------------------------------------------

    function test_access_startFunctions_onlyVault() public {
        bytes[2] memory calls = [abi.encodeCall(adapter.startToCore, (A)), abi.encodeCall(adapter.startToEvm, (A))];
        address[4] memory callers = [operator, stranger, delayedHolder, guardian];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                vm.prank(callers[j]);
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotVault.selector,
                        callers[j]
                    )
                );
                (bool ok, ) = address(adapter).call(calls[i]);
                assertTrue(ok, "the expected revert was consumed by the cheatcode");
            }
        }
        _assertIdleState();
    }

    function test_access_operatorFunctions_rejectEveryNonOperator() public {
        // a second holder that loses the role before the calls
        address revoked = makeAddr("revoked");
        accessManager.grantRole(Roles.ALPHA_ROLE, revoked, 0);
        accessManager.revokeRole(Roles.ALPHA_ROLE, revoked);

        bytes[4] memory calls = _operatorCalls();
        address[6] memory callers = [stranger, delayedHolder, guardian, revoked, address(vault), address(adapter)];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                vm.prank(callers[j]);
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                        callers[j]
                    )
                );
                (bool ok, ) = address(adapter).call(calls[i]);
                assertTrue(ok, "the expected revert was consumed by the cheatcode");
            }
        }
    }

    function test_access_operator_passesTheAccessCheckOnEveryOperatorFunction() public {
        // each call gets past the access check: the revert (if any) is a state revert, never CallerNotOperator
        vm.startPrank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        vm.expectRevert(_abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.abandon();
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.sweepToVault();
        vm.expectRevert(abi.encodeWithSelector(_sweepExceeds(), A, uint64(0)));
        adapter.sweepCoreToVault(A);
        vm.stopPrank();
    }

    function test_access_operatorAfterRevocation_isRejectedFromTheNextCall() public {
        address temp = makeAddr("temp");
        accessManager.grantRole(Roles.ALPHA_ROLE, temp, 0);

        vm.prank(temp);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();

        accessManager.revokeRole(Roles.ALPHA_ROLE, temp);

        vm.prank(temp);
        vm.expectRevert(_notOperator(temp));
        adapter.finalize();
    }

    function test_access_roleWithExecutionDelay_isNotAnOperator() public {
        (bool isMember, uint32 delay) = accessManager.hasRole(Roles.ALPHA_ROLE, delayedHolder);
        assertTrue(isMember, "the delayed holder is a member of the role");
        assertEq(delay, 1 hours);

        vm.prank(delayedHolder);
        vm.expectRevert(_notOperator(delayedHolder));
        adapter.finalize();
    }

    function test_access_roleChangeOfTheExecuteFunction_followsTheCurrentAuthority() public {
        // the operator is whoever holds the role that guards `execute` NOW: re-pointing the selector moves the access
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        accessManager.setTargetFunctionRole(address(vault), selectors, Roles.GUARDIAN_ROLE);

        vm.prank(operator);
        vm.expectRevert(_notOperator(operator));
        adapter.finalize();

        vm.prank(guardian);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
    }

    function test_access_closedVault_operatorCanStillFinalizeAbandonAndSweep() public {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        accessManager.updateTargetClosed(address(vault), true);
        (bool canCall, ) = accessManager.canCall(operator, address(vault), selectors[0]);
        assertFalse(canCall, "sanity: the vault target is closed, canCall would refuse the operator");

        _setCore(0);
        _startToCore(A);
        _setCore(A);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault));
        _assertSpotSend(0, address(vault), A);

        _setCore(0);
        vm.deal(address(adapter), 3 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 3 ether);

        // abandon in a closed vault too
        _startToCore(A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
    }

    function test_access_startFunctions_stillWorkForTheVaultWhenClosed() public {
        accessManager.updateTargetClosed(address(vault), true);
        _startToEvm(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
    }

    function test_access_vaultIsNotAnOperatorOfTheOperatorFunctions() public {
        vm.prank(address(vault));
        vm.expectRevert(_notOperator(address(vault)));
        adapter.finalize();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Revert precedence
    // ---------------------------------------------------------------------------------------------------------------

    function test_precedence_startToCore_vaultThenMinimumThenBusy() public {
        // not the vault wins over a below-minimum amount
        vm.prank(stranger);
        vm.expectRevert(_notVault(stranger));
        adapter.startToCore(MIN - 1);

        // the vault with a below-minimum amount while busy: the minimum is reported first
        _startToEvm(A);
        vm.prank(address(vault));
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.startToCore(MIN - 1);

        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.startToCore(A);
    }

    function test_precedence_startToEvm_vaultThenMinimumThenBusy() public {
        vm.prank(stranger);
        vm.expectRevert(_notVault(stranger));
        adapter.startToEvm(MIN - 1);

        _startToEvm(A);
        vm.prank(address(vault));
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.startToEvm(MIN - 1);

        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.startToEvm(A);
    }

    function test_precedence_finalize_operatorThenIdle() public {
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.finalize();

        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
    }

    function test_precedence_abandon_operatorThenPhaseThenTooEarlyThenCredit() public {
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.abandon();

        // phase before time: idle
        vm.prank(operator);
        vm.expectRevert(_abandonNotAllowed(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.abandon();

        // too early before the credit check: the credit has arrived but it is also too early
        _setCore(0);
        _startToCore(A);
        _setCore(A);
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(block.timestamp + 3600));
        adapter.abandon();

        // late enough: the credit-arrived refusal
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        vm.expectRevert(_abandonCreditArrived(A, A));
        adapter.abandon();
    }

    function test_precedence_sweepCoreToVault_operatorThenMinimumThenBusyThenBalance() public {
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.sweepCoreToVault(MIN - 1);

        // the minimum before busy and before the balance
        _startToEvm(A);
        vm.prank(operator);
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.sweepCoreToVault(MIN - 1);

        // busy before the balance
        vm.prank(operator);
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.sweepCoreToVault(A);
    }

    function test_precedence_sweepToVault_operatorThenBusyThenBalance() public {
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.sweepToVault();

        _startToEvm(A);
        vm.prank(operator);
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.sweepToVault();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // receive()
    // ---------------------------------------------------------------------------------------------------------------

    function test_receive_acceptsValueWithTheBareStipend() public {
        // `gas: 0` with value: the callee gets exactly the 2300 stipend, the budget of a WHYPE withdrawal
        (bool ok, ) = address(adapter).call{value: 1 ether, gas: 0}("");
        assertTrue(ok, "receive must fit in 2300 gas");
        assertEq(address(adapter).balance, 1 ether);
    }

    function test_receive_acceptsValueWithTheDeliveryBudgetOf9000() public {
        // `gas: 6700` plus the 2300 stipend is the 9000 gas budget of the HyperCore delivery transaction
        (bool ok, ) = address(adapter).call{value: 1 ether, gas: 6700}("");
        assertTrue(ok, "receive must fit in 9000 gas");
        assertEq(address(adapter).balance, 1 ether);
    }

    function test_receive_acceptsDonationFromAnyoneAndChangesNoTransferState() public {
        vm.deal(donor, 2 ether);
        vm.prank(donor);
        (bool ok, ) = address(adapter).call{value: 2 ether}("");
        assertTrue(ok);
        _assertIdleState();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // startToCore
    // ---------------------------------------------------------------------------------------------------------------

    function test_startToCore_recordsPhaseBaselinesAndMovesFundsToTheSystemAddress() public {
        uint64 reserve = 300_000;
        _setCore(reserve);
        _prepareToCore(A);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferStarted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            A,
            reserve,
            0
        );
        vm.prank(address(vault));
        adapter.startToCore(A);

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        assertEq(t.amount, A);
        assertEq(t.coreBaseline, reserve);
        assertEq(t.startedAt, uint64(block.timestamp));
        assertEq(t.evmBaseline, 0);
        assertEq(t.lastSubmittedAt, 0);
        assertEq(t.lastSubmittedL1Block, 0);
        assertEq(t.lastSubmittedAmount, 0);
        assertFalse(t.resubmitted);

        assertEq(SYSTEM.balance, A_WEI, "the unwrapped HYPE went to the system address");
        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(address(adapter)), 0, "exactly aEvm was unwrapped");
        assertEq(writer.actionsLength(), 0, "no HyperCore action is sent by the start");
        assertFalse(adapter.isIdle());
    }

    function test_startToCore_unwrapsOnlyTheTransferAmountAndKeepsForeignWhype() public {
        _setCore(0);
        _deliverWhypeToAdapter(A_WEI + 7 ether);
        vm.prank(address(vault));
        adapter.startToCore(A);
        assertEq(whype.balanceOf(address(adapter)), 7 ether, "foreign WHYPE stays");
        assertEq(SYSTEM.balance, A_WEI);
    }

    function test_startToCore_belowMinimumReverts() public {
        vm.prank(address(vault));
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.startToCore(MIN - 1);
    }

    function test_startToCore_exactMinimumIsAccepted() public {
        _setCore(0);
        _deliverWhypeToAdapter(uint256(MIN) * 1e10);
        vm.prank(address(vault));
        adapter.startToCore(MIN);
        assertEq(adapter.getTransfer().amount, MIN);
    }

    function test_startToCore_withoutEnoughWhypeReverts() public {
        _setCore(0);
        _deliverWhypeToAdapter(A_WEI - 1);
        vm.prank(address(vault));
        // the mock WHYPE reverts with empty data when the adapter's balance is below the withdrawn amount
        vm.expectCall(address(whype), abi.encodeWithSignature("withdraw(uint256)", A_WEI), 1);
        vm.expectRevert(bytes(""));
        adapter.startToCore(A);
        _assertIdleState();
    }

    function test_startToCore_failedNativeTransferToTheSystemAddressReverts() public {
        vm.etch(SYSTEM, hex"60006000fd"); // PUSH1 0 PUSH1 0 REVERT
        _setCore(0);
        _deliverWhypeToAdapter(A_WEI);
        vm.prank(address(vault));
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNativeTransferFailed.selector);
        adapter.startToCore(A);
        _assertIdleState();
        assertEq(whype.balanceOf(address(adapter)), A_WEI, "the revert undid the unwrap");
    }

    function test_startToCore_busyInEveryOpenPhase() public {
        IHyperCoreHypeBridgeAdapter.Phase[5] memory phases = [
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid
        ];
        for (uint256 i; i < phases.length; ++i) {
            _freshAdapter();
            _driveToPhase(phases[i]);
            assertEq(uint8(adapter.getTransfer().phase), uint8(phases[i]));

            _deliverWhypeToAdapter(A_WEI);
            vm.prank(address(vault));
            vm.expectRevert(_busy(phases[i]));
            adapter.startToCore(A);

            vm.prank(address(vault));
            vm.expectRevert(_busy(phases[i]));
            adapter.startToEvm(A);
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // startToEvm
    // ---------------------------------------------------------------------------------------------------------------

    function test_startToEvm_recordsPhaseAndBothBaselinesAndSendsNothing() public {
        uint64 reserve = 300_000;
        uint256 surplus = 3 ether;
        _setCore(reserve);
        vm.deal(address(adapter), surplus);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferStarted(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            A,
            reserve,
            surplus
        );
        _startToEvm(A);

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        assertEq(t.amount, A);
        assertEq(t.coreBaseline, reserve);
        assertEq(t.startedAt, uint64(block.timestamp));
        assertEq(t.evmBaseline, surplus);
        assertEq(t.lastSubmittedAt, 0);
        assertEq(t.lastSubmittedL1Block, 0);
        assertEq(t.lastSubmittedAmount, 0);
        assertFalse(t.resubmitted);
        assertEq(writer.actionsLength(), 0);
        assertEq(address(adapter).balance, surplus);
    }

    function test_startToEvm_belowMinimumReverts() public {
        vm.prank(address(vault));
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.startToEvm(MIN - 1);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // finalize: HyperEVM to HyperCore
    // ---------------------------------------------------------------------------------------------------------------

    function test_finalize_toCore_awaitingCredit_waitsUntilTheBalanceReachesBaselinePlusAmount() public {
        uint64 reserve = 300_000;
        _setCore(reserve);
        _startToCore(A);

        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));

        // no credit, one unit short: nothing is sent
        _setCore(reserve);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.finalize();

        _setCore(reserve + A - 1);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.finalize();
        assertEq(writer.actionsLength(), 0);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
    }

    function test_finalize_toCore_awaitingCredit_forwardsExactlyToTheVaultOnTheCredit() public {
        uint64 reserve = 300_000;
        _setCore(reserve);
        _startToCore(A);
        uint64 startedAt = adapter.getTransfer().startedAt;

        vm.warp(block.timestamp + 5);
        core.setL1BlockNumber(123);
        _setCore(reserve + A);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault));

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterActionSubmitted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            address(vault),
            A,
            false,
            123
        );
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault));

        _assertSpotSend(0, address(vault), A);
        assertEq(writer.actionsLength(), 1);

        // the state is kept, not cleared, after the send
        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertEq(t.amount, A);
        assertEq(t.coreBaseline, reserve);
        assertEq(t.startedAt, startedAt);
        assertEq(t.evmBaseline, 0);
        assertEq(t.lastSubmittedAt, uint64(block.timestamp));
        assertEq(t.lastSubmittedL1Block, 123);
        assertEq(t.lastSubmittedAmount, A);
        assertFalse(t.resubmitted);
    }

    function test_finalize_toCore_creditCountsTotalIncludingHold() public {
        _setCore(0);
        _startToCore(A);
        _setCoreWithHold(A, A); // everything on hold: the threshold reads `total`
        vm.prank(operator);
        adapter.finalize();
        _assertSpotSend(0, address(vault), A);
    }

    function test_finalize_toCore_submitted_notIdleWhileTheDebitIsNotVisible() public {
        _toCoreSubmitted(300_000, A);

        assertFalse(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));

        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();
        assertEq(writer.actionsLength(), 1, "no second action");
    }

    function test_finalize_toCore_submitted_debitVisibleMeansIdleWithoutAnOperatorCall() public {
        _toCoreSubmitted(300_000, A);
        _setCore(300_000); // HyperCore applied the forward: the debit is visible

        assertTrue(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        // the stored phase is unchanged until the next call records the completion
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
    }

    function test_finalize_toCore_submitted_noneRecordsTheCompletion() public {
        _toCoreSubmitted(300_000, A);
        _setCore(300_000);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            A
        );
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        assertEq(writer.actionsLength(), 1, "completion sends nothing");
        _assertIdleState();
    }

    function test_finalize_toCore_nextStartSettlesTheResolvedTransferAndProceedsAtOnce() public {
        _toCoreSubmitted(0, A);
        _setCore(0); // the forward was applied

        // second transfer right away: no operator call in between
        _prepareToCore(A * 2);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            A
        );
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferStarted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            A * 2,
            0,
            0
        );
        vm.prank(address(vault));
        adapter.startToCore(A * 2);

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        assertEq(t.amount, A * 2);
        assertEq(t.lastSubmittedAt, 0, "the data of the previous transfer is gone");
        assertFalse(t.resubmitted);
    }

    function test_finalize_toCore_startRefusedBeforeTheDebitIsVisible() public {
        _toCoreSubmitted(0, A);

        _deliverWhypeToAdapter(A_WEI);
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.startToCore(A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // finalize: HyperCore to HyperEVM
    // ---------------------------------------------------------------------------------------------------------------

    function test_finalize_toEvm_awaitingCredit_waitsThenBridgesOut() public {
        uint64 reserve = 300_000;
        _setCore(reserve);
        _startToEvm(A);

        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.finalize();

        _setCore(reserve + A - 1);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.finalize();
        assertEq(writer.actionsLength(), 0);

        core.setL1BlockNumber(321);
        _setCore(reserve + A);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut));

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterActionSubmitted(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            SYSTEM,
            A,
            false,
            321
        );
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut));
        _assertSpotSend(0, SYSTEM, A);

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        assertEq(t.amount, A);
        assertEq(t.coreBaseline, reserve);
        assertEq(t.evmBaseline, 0);
        assertEq(t.lastSubmittedAt, uint64(block.timestamp));
        assertEq(t.lastSubmittedL1Block, 321);
        assertEq(t.lastSubmittedAmount, A);
        assertFalse(t.resubmitted);
    }

    function test_finalize_toEvm_submitted_debitVisibleButNoDeliveryYetWaits() public {
        uint64 reserve = 300_000;
        _toEvmSubmitted(reserve, 0, A);
        _setCore(reserve); // the bridge-out was applied, the native delivery has not arrived

        assertFalse(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();

        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.startToEvm(A);
    }

    function test_finalize_toEvm_normalRoute_secondFinalizeWrapsPaysExactlyAndEndsIdle() public {
        uint64 reserve = 300_000;
        _toEvmSubmitted(reserve, 0, A);
        _setCore(reserve); // debit visible
        vm.deal(address(adapter), A_WEI); // the delivery

        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterPaidToVault(A_WEI);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid,
            A
        );
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));

        assertEq(whype.balanceOf(address(vault)), A_WEI, "the vault got exactly aEvm WHYPE");
        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, 0);
        assertEq(writer.actionsLength(), 1, "no further action");
        _assertIdleState();
        assertTrue(adapter.isIdle());
    }

    function test_finalize_toEvm_preExistingNativeSurplus_fullDeliveryPaysExactlyAEvmAndKeepsTheSurplus() public {
        uint256 surplus = 2 ether + 123;
        _toEvmSubmitted(0, surplus, A);
        _setCore(0);
        vm.deal(address(adapter), surplus + A_WEI);

        vm.prank(operator);
        adapter.finalize();

        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(address(adapter).balance, surplus, "the earlier surplus is left in place");
    }

    function test_finalize_toEvm_preExistingNativeSurplus_reducedDeliveryDoesNotCompleteFromTheSurplus() public {
        uint256 surplus = 2 ether;
        _toEvmSubmitted(0, surplus, A);
        _setCore(0);
        // the native balance alone is far above aEvm, but the delivery came up one wei short of `E + aEvm`
        vm.deal(address(adapter), surplus + A_WEI - 1);
        assertGt(address(adapter).balance, A_WEI);

        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();
        assertEq(whype.balanceOf(address(vault)), 0, "nothing was paid from the surplus");

        // the missing wei arrives: now it completes
        vm.deal(address(adapter), surplus + A_WEI);
        vm.prank(operator);
        adapter.finalize();
        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(address(adapter).balance, surplus);
        _assertIdleState();
    }

    function test_finalize_toEvm_donationBeforeTheDebit_paysTheVaultAndStaysBusyUntilTheDebitIsVisible() public {
        // reserve B = 10a, E = 0: HyperCore balance 10a + a after the vault's account sent `a`
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        assertEq(uint256(core.getSpotBalance(address(adapter), HYPE_INDEX).total), uint256(reserve) + A);

        // a donor sends aEvm natively before the bridge-out action is applied
        vm.deal(address(adapter), A_WEI);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(whype.balanceOf(address(vault)), A_WEI, "the vault is paid from the donation");

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        assertEq(t.amount, A, "the data stays until the debit is visible");
        assertEq(t.coreBaseline, reserve);

        // not free: a start before the debit would take its baseline before the late debit
        assertFalse(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        adapter.startToEvm(A);

        // the bridge-out action is applied late and its delivery lands as surplus
        _setCore(reserve);
        vm.deal(address(adapter), A_WEI);
        assertTrue(adapter.isIdle());

        // the next start takes fresh baselines: the late delivery is surplus (E), not a credit
        _startToEvm(A);
        IHyperCoreHypeBridgeAdapter.TransferState memory next = adapter.getTransfer();
        assertEq(next.evmBaseline, A_WEI);
        assertEq(next.coreBaseline, reserve);
        assertEq(uint8(next.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
    }

    function test_finalize_toEvm_donationCase_lateDeliverySurplusGoesToTheVaultBySweep() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();

        _setCore(reserve);
        vm.deal(address(adapter), A_WEI); // the late delivery

        vm.prank(operator);
        adapter.sweepToVault(); // settles ToEvmPaid first (debit visible)

        // vault gained the donation and the delivery: nothing is lost, nothing stays in the adapter
        assertEq(whype.balanceOf(address(vault)), 2 * A_WEI);
        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(address(adapter)), 0);
        _assertIdleState();
    }

    function test_finalize_toEvm_paid_debitVisibleThenFinalizeReturnsNoneAndCompletes() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        _setCore(reserve);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid,
            A
        );
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
    }

    function test_finalize_toEvm_deliveryTakesPrecedenceOverResubmission() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        _passRetryGate();
        vm.deal(address(adapter), A_WEI);
        // retry gate is open and the debit is hidden, yet the delivery is there: pay, do not resubmit
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        vm.prank(operator);
        adapter.finalize();
        assertEq(writer.actionsLength(), 1);
        assertEq(whype.balanceOf(address(vault)), A_WEI);
    }

    function test_finalize_toEvm_twoTransfersBackToBackWithoutOperatorCallsBetweenPayoutAndStart() public {
        _toEvmSubmitted(0, 0, A);
        _setCore(0);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize(); // idle at once

        _setCore(0);
        _startToEvm(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        assertEq(adapter.getTransfer().evmBaseline, 0);
    }

    function test_finalize_otherPhaseStatesReturnTheirOwnPhaseInTheNothingToDoError() public {
        // one error shape for waiting and for resubmission too early: the argument names the phase
        _toCoreSubmitted(0, A);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        _freshAdapter();
        _toEvmSubmitted(0, 0, A);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Resubmission
    // ---------------------------------------------------------------------------------------------------------------

    function test_resubmit_paceGate_needsBothTheRetryDelayAndALaterHyperCoreBlock() public {
        _toCoreSubmitted(0, A);
        uint64 submittedBlock = adapter.getTransfer().lastSubmittedL1Block;

        // neither
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        // delay passed, same block
        vm.warp(block.timestamp + 10);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        // later block, delay one second short
        _freshAdapter();
        _toCoreSubmitted(0, A);
        vm.warp(block.timestamp + 9);
        core.setL1BlockNumber(submittedBlock + 1);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        // both
        vm.warp(block.timestamp + 1);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit));
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit));
    }

    function test_resubmit_toCore_reserveBelowAmount_resendsExactlyTheAmountToTheVault() public {
        uint64 reserve = A / 2;
        _toCoreSubmitted(reserve, A);
        _passRetryGate();
        uint64 l1Block = core.getL1BlockNumber();

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterActionSubmitted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            address(vault),
            A,
            true,
            l1Block
        );
        vm.prank(operator);
        adapter.finalize();

        assertEq(writer.actionsLength(), 2);
        _assertSpotSend(1, address(vault), A);

        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertTrue(t.resubmitted);
        assertEq(t.lastSubmittedAt, uint64(block.timestamp));
        assertEq(t.lastSubmittedL1Block, core.getL1BlockNumber());
        assertEq(t.lastSubmittedAmount, A);
        assertEq(t.amount, A, "the transfer amount itself is unchanged");
        assertEq(t.coreBaseline, reserve);
    }

    function test_resubmit_toCore_reserveAtLeastTheAmount_sendsTotalMinusAmountPlusOne() public {
        uint64 reserve = 4 * A;
        _toCoreSubmitted(reserve, A);
        _passRetryGate();

        vm.prank(operator);
        adapter.finalize();

        // total = 5a, so x = 5a - a + 1 = 4a + 1
        _assertSpotSend(1, address(vault), 4 * A + 1);
        assertEq(adapter.getTransfer().lastSubmittedAmount, 4 * A + 1);
        assertEq(adapter.getTransfer().amount, A);
    }

    function test_resubmit_amountBoundary_reserveJustBelowAndExactlyAtTheAmount() public {
        // reserve a-1: total 2a-1, total-a+1 = a, so exactly a
        uint64 xBelow = _resubmitAmountToCore(A, A - 1, 2 * A - 1);
        assertEq(xBelow, A);
        // reserve a: total 2a, total-a+1 = a+1
        uint64 xAt = _resubmitAmountToCore(A, A, 2 * A);
        assertEq(xAt, A + 1);
    }

    function test_resubmit_usesTheCurrentBalanceIncludingADonation() public {
        // baseline 0, a credited; a donor adds 2a on top: total 3a, x = 3a - a + 1
        uint64 x = _resubmitAmountToCore(A, 0, 3 * A);
        assertEq(x, 2 * A + 1);
    }

    function test_resubmit_toEvm_sendsToTheSystemAddressWithTheSameAmountRule() public {
        _toEvmSubmitted(4 * A, 0, A);
        _passRetryGate();
        uint64 l1Block = core.getL1BlockNumber();

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterActionSubmitted(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            SYSTEM,
            4 * A + 1,
            true,
            l1Block
        );
        vm.prank(operator);
        adapter.finalize();

        _assertSpotSend(1, SYSTEM, 4 * A + 1);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        assertTrue(adapter.getTransfer().resubmitted);
    }

    function test_resubmit_inToEvmPaid_goesToTheSystemAddress() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        vm.deal(address(adapter), A_WEI); // donation: paid, debit still hidden
        vm.prank(operator);
        adapter.finalize();
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));

        _passRetryGate();
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit));
        vm.prank(operator);
        adapter.finalize();

        // total = 11a, x = 10a + 1
        _assertSpotSend(1, SYSTEM, 10 * A + 1);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));
        assertTrue(adapter.getTransfer().resubmitted);
        assertEq(whype.balanceOf(address(vault)), A_WEI, "the payout is not repeated");
    }

    function test_resubmit_repeatedResubmissionsKeepTheInvariantAndThePace() public {
        _toCoreSubmitted(2 * A, A); // total 3a
        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // x1 = 2a + 1
        _assertSpotSend(1, address(vault), 2 * A + 1);

        // paced again
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // the balance still shows the amount: again 2a + 1
        _assertSpotSend(2, address(vault), 2 * A + 1);
        assertEq(writer.actionsLength(), 3);
        assertTrue(adapter.getTransfer().resubmitted);
    }

    function testFuzz_resubmit_pendingActionsNeverFitTogetherInTheBalance(
        uint64 amount_,
        uint64 reserve_,
        uint64 extra_
    ) public {
        uint64 a = uint64(bound(amount_, MIN, 1e15));
        uint64 b = uint64(bound(reserve_, 0, 1e15));
        uint64 extra = uint64(bound(extra_, 0, 1e15));
        uint64 total = b + a + extra;

        uint64 x = _resubmitAmountToCore(a, b, total);

        assertGe(x, a, "never below the transfer amount");
        assertLe(x, total, "never more than the balance");
        assertGt(uint256(a) + x, total, "the earlier and the new action cannot both fit");
    }

    function test_resubmit_feeArithmetic_amountAboveFeeFitsAmountAtOrBelowFeeNeverFits() public {
        // a sender fee `f` per action: the resubmission fits only when x + f <= total
        uint64 a = A;
        for (uint64 f = a - 1; f <= a + 1; ++f) {
            for (uint64 reserve = 0; reserve <= 3 * a; reserve += a / 5) {
                uint64 total = reserve + a;
                uint64 x = _resubmitAmountToCore(a, reserve, total);
                bool fits = uint256(x) + f <= total;
                if (f < a && reserve >= f) {
                    assertTrue(fits, "a > f and a reserve of at least f: the resubmission fits");
                }
                if (f >= a) {
                    assertFalse(fits, "a <= f: no balance makes the resubmission fit");
                }
            }
        }
    }

    function test_resubmit_feeArithmetic_amountAboveFeeButSmallReserveDoesNotFit() public {
        uint64 a = A;
        uint64 f = a - 1;
        uint64 reserve = f - 1; // below the fee: not enough left after the pending action
        uint64 x = _resubmitAmountToCore(a, reserve, reserve + a);
        assertGt(uint256(x) + f, uint256(reserve) + a);
    }

    function test_resubmit_afterTheDebitIsVisible_noResubmission() public {
        _toCoreSubmitted(2 * A, A);
        _setCore(2 * A);
        _passRetryGate();
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        vm.prank(operator);
        adapter.finalize();
        assertEq(writer.actionsLength(), 1, "completion, not a second action");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Quiet delay after a resubmission
    // ---------------------------------------------------------------------------------------------------------------

    function test_quiet_afterAResubmission_adapterIsFreeOnlyAfterTheQuietDelay() public {
        _toCoreSubmitted(0, A);
        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // resubmission at time T
        uint256 resubmittedAt = block.timestamp;

        _setCore(0); // the debit is visible

        // before the quiet delay: not idle, start refused, finalize waits
        vm.warp(resubmittedAt + 3599);
        assertFalse(adapter.isIdle());
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        _deliverWhypeToAdapter(A_WEI);
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.startToCore(A);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        // exactly at the quiet delay
        vm.warp(resubmittedAt + 3600);
        assertTrue(adapter.isIdle());
        _startToCore(A);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
    }

    function test_quiet_withoutAResubmission_noQuietDelayApplies() public {
        _toCoreSubmitted(0, A);
        _setCore(0);
        assertTrue(adapter.isIdle(), "the normal route is free as soon as the debit is visible");
    }

    function test_quiet_toEvmPayoutAfterResubmission_staysPaidUntilQuietPasses() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // resubmission
        uint256 resubmittedAt = block.timestamp;

        // the action is applied, the delivery arrives
        _setCore(reserve);
        vm.deal(address(adapter), A_WEI);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(
            uint8(adapter.getTransfer().phase),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid),
            "the debit is visible but the quiet delay has not passed"
        );
        assertFalse(adapter.isIdle());

        vm.warp(resubmittedAt + 3600);
        assertTrue(adapter.isIdle());
        vm.prank(operator);
        step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
    }

    function test_donationAfterRecordedCompletion_doesNotBlockTheNextStart() public {
        _toCoreSubmitted(0, A); // total = a, forward to the vault sent
        _setCore(0); // HyperCore applied the forward: debit visible

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None), "completion is recorded");
        _assertIdleState();
        assertTrue(adapter.isIdle());

        _setCore(A); // a donor sends `a` to the adapter's HyperCore account after the completion was recorded
        assertTrue(adapter.isIdle(), "the donation does not reopen the transfer");

        _startToCore(A);
        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        assertEq(t.coreBaseline, A, "the new transfer takes a fresh baseline that includes the donation");
        assertFalse(t.resubmitted);
        assertEq(writer.actionsLength(), 1, "no resubmission was needed");
    }

    function test_donationInToCoreSubmitted_hidesTheDebitForcesAResubmissionAndTheVaultGains() public {
        _toCoreSubmitted(0, A); // total = a, forward to the vault sent
        _setCore(0); // HyperCore applied the forward: debit visible
        _setCore(A); // a donor sends `a` to the adapter's HyperCore account: the debit is hidden

        assertFalse(adapter.isIdle());
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.startToCore(A);

        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // resubmission: x = max(a, 1) = a
        _assertSpotSend(1, address(vault), A);

        // ledger: both actions send to the vault only; the donor's `a` plus the adapter's own `a` all go to the vault
        (address d0, , uint64 a0) = _decodeAction(0);
        (address d1, , uint64 a1) = _decodeAction(1);
        assertEq(d0, address(vault));
        assertEq(d1, address(vault));
        assertEq(uint256(a0) + a1, 2 * uint256(A), "no funds lost, the vault gains the donation");

        // the resubmission is applied: balance back to 0; the quiet delay (one hour) is the last hold
        _setCore(0);
        assertFalse(adapter.isIdle());
        vm.warp(block.timestamp + 3600);
        assertTrue(adapter.isIdle());
    }

    // ---------------------------------------------------------------------------------------------------------------
    // abandon
    // ---------------------------------------------------------------------------------------------------------------

    function test_abandon_toCoreAwaitingCredit_clearsTheTransferAfterTheQuietDelay() public {
        _setCore(300_000);
        _startToCore(A);
        uint256 startedAt = block.timestamp;

        vm.warp(startedAt + 3599);
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(startedAt + 3600));
        adapter.abandon();
        _assertNotIdleState(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit);

        vm.warp(startedAt + 3600);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferAbandoned(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            A
        );
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
        assertEq(writer.actionsLength(), 0);
    }

    function test_abandon_toEvmAwaitingCredit_clearsTheTransferAfterTheQuietDelay() public {
        _setCore(300_000);
        _startToEvm(A);
        uint256 startedAt = block.timestamp;

        vm.warp(startedAt + 3599);
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(startedAt + 3600));
        adapter.abandon();

        vm.warp(startedAt + 3600);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferAbandoned(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            A
        );
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
    }

    function test_abandon_refusedWhenTheCreditHasArrived() public {
        _setCore(300_000);
        _startToEvm(A);
        _setCore(300_000 + A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        vm.expectRevert(_abandonCreditArrived(300_000 + A, 300_000 + A));
        adapter.abandon();

        // one unit short of the threshold is still abandonable
        _setCore(300_000 + A - 1);
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
    }

    /// @dev After the forward to the vault and after the payout the transfer is completed or resubmitted, never
    ///      given up. `ToEvmSubmitted` has its own rule, see the tests below.
    function test_abandon_refusedAfterTheForwardToTheVaultAndAfterThePayout() public {
        IHyperCoreHypeBridgeAdapter.Phase[2] memory phases = [
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid
        ];
        for (uint256 i; i < phases.length; ++i) {
            _freshAdapter();
            _driveToPhase(phases[i]);
            vm.warp(block.timestamp + 10 days);
            vm.prank(operator);
            vm.expectRevert(_abandonNotAllowed(phases[i]));
            adapter.abandon();
            assertEq(uint8(adapter.getTransfer().phase), uint8(phases[i]), "nothing was cleared");
        }
    }

    function test_abandon_toEvmSubmitted_clearsTheTransferWhenTheDeliveryNeverArrived() public {
        _toEvmSubmitted(300_000, 0, A);
        uint256 submittedAt = block.timestamp;
        // the debit of the bridge-out is visible, nothing was delivered
        _setCore(300_000);

        vm.warp(submittedAt + 3599);
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(submittedAt + 3600));
        adapter.abandon();

        vm.warp(submittedAt + 3600);
        vm.prank(stranger);
        vm.expectRevert(_notOperator(stranger));
        adapter.abandon();

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferAbandoned(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            A
        );
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
        assertEq(adapter.balanceOf(address(vault)), 0, "an abandoned transfer is not a delivery");
    }

    function test_abandon_toEvmSubmitted_quietDelayRunsFromTheLastAction() public {
        _setCore(300_000);
        _startToEvm(A);
        _setCore(300_000 + A);
        // the bridge-out is sent 1,000 s after the start
        vm.warp(block.timestamp + 1_000);
        vm.prank(operator);
        adapter.finalize();
        uint256 submittedAt = block.timestamp;
        _setCore(300_000);

        // an hour after the start is not enough
        vm.warp(submittedAt + 3599);
        vm.prank(operator);
        vm.expectRevert(_abandonTooEarly(submittedAt + 3600));
        adapter.abandon();
    }

    function test_abandon_toEvmSubmitted_refusedWhileTheBridgeOutDebitIsNotVisible() public {
        _toEvmSubmitted(300_000, 0, A);
        vm.warp(block.timestamp + 10 days);

        // the HyperCore balance still shows the amount: the action was not applied, it is resubmitted
        vm.prank(operator);
        vm.expectRevert(_abandonCreditArrived(300_000 + A, 300_000 + A));
        adapter.abandon();
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
    }

    function test_abandon_toEvmSubmitted_refusedWhileTheAdapterHoldsTheAmountNatively() public {
        // with a native surplus E on the adapter at the start
        uint256 surplus = 1 ether;
        _toEvmSubmitted(300_000, surplus, A);
        _setCore(300_000);
        vm.warp(block.timestamp + 10 days);

        // the delivery arrived: finalize pays the vault
        vm.deal(address(adapter), surplus + A_WEI);
        vm.prank(operator);
        vm.expectRevert(_abandonDeliveryArrived(surplus + A_WEI, A_WEI));
        adapter.abandon();

        // the amount alone, without the baseline surplus, is still refused: the rule ignores the baseline
        vm.deal(address(adapter), A_WEI);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "below E + aEvm");
        vm.prank(operator);
        vm.expectRevert(_abandonDeliveryArrived(A_WEI, A_WEI));
        adapter.abandon();

        // one wei short of the amount is abandonable
        vm.deal(address(adapter), A_WEI - 1);
        vm.prank(operator);
        adapter.abandon();
        _assertIdleState();
    }

    function test_abandon_lateCreditAfterAbandonIsSurplusNotACreditOfTheNextTransfer() public {
        uint64 reserve = 300_000;
        _setCore(reserve);
        _startToCore(A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();

        // the credit of the abandoned transfer arrives late
        _setCore(reserve + A);

        // a new transfer takes a fresh baseline that includes the late credit
        _startToCore(A);
        assertEq(adapter.getTransfer().coreBaseline, reserve + A);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.finalize();
        assertEq(writer.actionsLength(), 0, "the surplus does not stand in for the new credit");

        // only the new credit completes the step
        _setCore(reserve + 2 * A);
        vm.prank(operator);
        adapter.finalize();
        _assertSpotSend(0, address(vault), A);
    }

    function test_abandon_lateCreditSurplusReturnsToTheVaultBySweepOnCore() public {
        uint64 reserve = 0;
        _setCore(reserve);
        _startToCore(A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();
        _setCore(A); // late credit

        vm.prank(operator);
        adapter.sweepCoreToVault(A);
        _assertSpotSend(0, address(vault), A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // sweepToVault
    // ---------------------------------------------------------------------------------------------------------------

    function test_sweepToVault_wrapsAllNativeAndTransfersAllWhypeToTheVaultOnly() public {
        vm.deal(address(adapter), 3 ether);
        _deliverWhypeToAdapter(2 ether);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterSweptToVault(3 ether, 5 ether);
        vm.prank(operator);
        adapter.sweepToVault();

        assertEq(whype.balanceOf(address(vault)), 5 ether);
        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(operator), 0, "not to the caller");
        assertEq(operator.balance, 0);
        assertEq(whype.balanceOf(stranger), 0);
    }

    function test_sweepToVault_onlyNativeAndOnlyWhypeEachWork() public {
        vm.deal(address(adapter), 1 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 1 ether);

        _deliverWhypeToAdapter(2 ether);
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), 3 ether);
    }

    function test_sweepToVault_nothingToSweepReverts() public {
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.sweepToVault();
    }

    function test_sweepToVault_refusedWhileBusyInEveryOpenPhase() public {
        IHyperCoreHypeBridgeAdapter.Phase[5] memory phases = [
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid
        ];
        for (uint256 i; i < phases.length; ++i) {
            _freshAdapter();
            _driveToPhase(phases[i]);
            vm.deal(address(adapter), address(adapter).balance + 1 ether);
            vm.prank(operator);
            vm.expectRevert(_busy(phases[i]));
            adapter.sweepToVault();
        }
    }

    function test_sweepToVault_settlesAResolvedTransferFirst() public {
        _toCoreSubmitted(0, A);
        _setCore(0);
        vm.deal(address(adapter), 1 ether);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            A
        );
        vm.prank(operator);
        adapter.sweepToVault();
        _assertIdleState();
        assertEq(whype.balanceOf(address(vault)), 1 ether);
    }

    function test_sweepToVault_foreignWhypeAndNativeAroundATransferAreSweptToTheVaultNotLost() public {
        // foreign deposits before, during and after a transfer to HyperEVM
        _deliverWhypeToAdapter(1 ether);
        vm.deal(address(adapter), 2 ether);
        _toEvmSubmitted(0, 2 ether, A);
        _deliverWhypeToAdapter(3 ether); // during
        _setCore(0);
        vm.deal(address(adapter), 2 ether + A_WEI);
        vm.prank(operator);
        adapter.finalize();

        assertEq(whype.balanceOf(address(vault)), A_WEI, "only the transfer amount was paid");
        _deliverWhypeToAdapter(0.5 ether); // after (adds to the 4 ether held)
        vm.prank(operator);
        adapter.sweepToVault();
        assertEq(whype.balanceOf(address(vault)), A_WEI + 2 ether + 4.5 ether);
        assertEq(whype.balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // sweepCoreToVault
    // ---------------------------------------------------------------------------------------------------------------

    function test_sweepCore_belowMinimumReverts() public {
        _setCore(10 * A);
        vm.prank(operator);
        vm.expectRevert(_belowMinimum(MIN - 1));
        adapter.sweepCoreToVault(MIN - 1);
    }

    function test_sweepCore_exceedingTheFreeBalanceReverts() public {
        _setCore(A);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(_sweepExceeds(), A + 1, A));
        adapter.sweepCoreToVault(A + 1);
        assertEq(writer.actionsLength(), 0);
        _assertIdleState();
    }

    function test_sweepCore_boundIsTotalMinusHoldNotTotal() public {
        uint64 hold = 2 * A;
        _setCoreWithHold(5 * A, hold);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(_sweepExceeds(), 5 * A, 3 * A));
        adapter.sweepCoreToVault(5 * A);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(_sweepExceeds(), 3 * A + 1, 3 * A));
        adapter.sweepCoreToVault(3 * A + 1);

        vm.prank(operator);
        adapter.sweepCoreToVault(3 * A);
        _assertSpotSend(0, address(vault), 3 * A);
    }

    function test_sweepCore_holdAboveTotalLeavesNothingToSweep() public {
        _setCoreWithHold(A, 2 * A);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(_sweepExceeds(), MIN, uint64(0)));
        adapter.sweepCoreToVault(MIN);
    }

    function test_sweepCore_recordsATrackedToCoreSubmittedTransfer() public {
        _setCore(5 * A);
        uint64 l1Block = core.getL1BlockNumber();

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreSweepStarted(2 * A, 3 * A);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterActionSubmitted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            address(vault),
            2 * A,
            false,
            l1Block
        );
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);

        _assertSpotSend(0, address(vault), 2 * A);
        IHyperCoreHypeBridgeAdapter.TransferState memory t = adapter.getTransfer();
        assertEq(uint8(t.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertEq(t.amount, 2 * A);
        assertEq(t.coreBaseline, 3 * A);
        assertEq(t.startedAt, uint64(block.timestamp));
        assertEq(t.evmBaseline, 0);
        assertEq(t.lastSubmittedAt, uint64(block.timestamp));
        assertEq(t.lastSubmittedAmount, 2 * A);
        assertFalse(t.resubmitted);
    }

    function test_sweepCore_blocksStartsUntilTheDebitIsVisible() public {
        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);

        assertFalse(adapter.isIdle());
        _deliverWhypeToAdapter(A_WEI);
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.startToCore(A);
        vm.prank(address(vault));
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.startToEvm(A);

        _setCore(3 * A); // applied
        assertTrue(adapter.isIdle());
        _startToCore(A);
        assertEq(adapter.getTransfer().coreBaseline, 3 * A);
    }

    function test_sweepCore_isResubmittedByTheSameRules() public {
        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A); // B = 3a, threshold 5a

        _passRetryGate();
        vm.prank(operator);
        adapter.finalize();
        // total 5a, a' = 2a: x = max(2a, 5a - 2a + 1) = 3a + 1
        _assertSpotSend(1, address(vault), 3 * A + 1);
        assertTrue(adapter.getTransfer().resubmitted);
    }

    function test_sweepCore_refusedWhileBusy() public {
        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);

        vm.prank(operator);
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.sweepCoreToVault(A);
    }

    function test_sweepCore_settlesAResolvedTransferThenSweeps() public {
        _toCoreSubmitted(0, A);
        _setCore(A - 1); // the forward was applied and a donation left less than the threshold: resolved

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferCompleted(
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
            A
        );
        vm.prank(operator);
        adapter.sweepCoreToVault(A - 1);
        _assertSpotSend(1, address(vault), A - 1);
        assertEq(adapter.getTransfer().amount, A - 1);
    }

    function test_sweepCore_hiddenDebitKeepsTheAdapterBusy() public {
        _toCoreSubmitted(0, A);
        _setCore(2 * A); // the debit is hidden by a donation
        vm.prank(operator);
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.sweepCoreToVault(A);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Foreign deposits and precompile failures
    // ---------------------------------------------------------------------------------------------------------------

    function test_foreignCoreDonationWhileAwaitingCredit_meetsTheThresholdAndTheVaultGains() public {
        _setCore(0);
        _startToCore(A);
        _setCore(A); // donor sends the amount before the real credit
        vm.prank(operator);
        adapter.finalize();
        _assertSpotSend(0, address(vault), A);
        // the real credit then arrives: surplus, swept later
        _setCore(A);
        assertFalse(
            adapter.isIdle(),
            "the late real credit hides the debit: the adapter stays busy until it is visible"
        );
    }

    function test_foreignNativeBeforeTheStartIsSurplusNotDelivery() public {
        vm.deal(address(adapter), 4 ether);
        _setCore(0);
        _startToEvm(A);
        _setCore(A);
        vm.prank(operator);
        adapter.finalize(); // bridge-out sent
        _setCore(0);
        // no delivery yet, only the old surplus
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();
    }

    function test_precompileFailure_startToCoreReverts() public {
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        _deliverWhypeToAdapter(A_WEI);
        vm.prank(address(vault));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, SPOT_BALANCE_PRECOMPILE)
        );
        adapter.startToCore(A);
        _assertIdleState();
    }

    function test_precompileFailure_startToEvmReverts() public {
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        vm.prank(address(vault));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, SPOT_BALANCE_PRECOMPILE)
        );
        adapter.startToEvm(A);
    }

    function test_precompileFailure_finalizeViewsAbandonAndSweepCoreRevertWithoutChangingState() public {
        _setCore(0);
        _startToEvm(A);
        _setCore(A);
        vm.prank(operator);
        adapter.finalize();

        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreLib.HyperCorePrecompileFailed.selector,
            SPOT_BALANCE_PRECOMPILE
        );

        vm.prank(operator);
        vm.expectRevert(expected);
        adapter.finalize();

        vm.expectRevert(expected);
        adapter.nextStep();

        // no read is needed to answer `isIdle` in this phase
        assertFalse(adapter.isIdle());

        assertEq(
            uint8(adapter.getTransfer().phase),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted),
            "state is readable and unchanged"
        );
    }

    function test_precompileFailure_abandonAndSweepCoreRevert() public {
        _setCore(0);
        _startToEvm(A);
        vm.warp(block.timestamp + 3600);
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreLib.HyperCorePrecompileFailed.selector,
            SPOT_BALANCE_PRECOMPILE
        );
        vm.prank(operator);
        vm.expectRevert(expected);
        adapter.abandon();

        _freshAdapter();
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        vm.prank(operator);
        vm.expectRevert(expected);
        adapter.sweepCoreToVault(A);
    }

    function test_precompileFailure_l1BlockReadFailureStopsASubmission() public {
        _setCore(0);
        _startToEvm(A);
        _setCore(A);
        core.setFail(L1_BLOCK_PRECOMPILE, true);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, L1_BLOCK_PRECOMPILE));
        adapter.finalize();
        assertEq(writer.actionsLength(), 0);
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Full routes
    // ---------------------------------------------------------------------------------------------------------------

    function test_route_toCore_fullTransferAndTheNextOneWithOneOperatorCallEach() public {
        uint64 reserve = 200_000;
        _setCore(reserve);
        uint256 vaultWhypeBefore = whype.balanceOf(address(vault));
        _startToCore(A);
        assertEq(SYSTEM.balance, A_WEI);

        _setCore(reserve + A); // HyperCore credits the system-address deposit
        vm.prank(operator);
        adapter.finalize(); // the only operator call
        _assertSpotSend(0, address(vault), A);

        _setCore(reserve); // forward applied
        _startToCore(A);
        _setCore(reserve + A);
        vm.prank(operator);
        adapter.finalize();
        _assertSpotSend(1, address(vault), A);
        assertEq(SYSTEM.balance, 2 * A_WEI);
        assertEq(whype.balanceOf(address(vault)), vaultWhypeBefore, "the vault only moves WHYPE out on this route");
    }

    function test_route_toEvm_fullTransferTwoOperatorCallsAndTheNextOne() public {
        uint64 reserve = 200_000;
        for (uint256 round; round < 2; ++round) {
            _setCore(reserve);
            _startToEvm(A);
            _setCore(reserve + A);
            vm.prank(operator);
            IHyperCoreHypeBridgeAdapter.Step first = adapter.finalize();
            assertEq(uint8(first), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut));
            _assertSpotSend(round, SYSTEM, A);

            _setCore(reserve);
            vm.deal(address(adapter), address(adapter).balance + A_WEI);
            vm.prank(operator);
            IHyperCoreHypeBridgeAdapter.Step second = adapter.finalize();
            assertEq(uint8(second), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
            assertEq(whype.balanceOf(address(vault)), A_WEI * (round + 1));
        }
        assertEq(address(adapter).balance, 0);
        assertEq(whype.balanceOf(address(adapter)), 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Delivered counter: `balanceOf(vault)` as the adapter's own record of what it delivered to the vault
    // ---------------------------------------------------------------------------------------------------------------

    uint256 internal constant SLOT_CORE_SWEEP_MARKER = 3;
    uint256 internal constant SLOT_DELIVERED_COUNTER = 5;

    function test_delivered_balanceOfOtherAccountsIsZeroInEveryState() public {
        address[6] memory others = [operator, stranger, donor, address(adapter), address(whype), address(0)];

        // a payout is recorded and an open forward is visible: the vault sees them, nobody else does
        _toEvmSubmitted(10 * A, 0, A);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "sanity: the vault sees the payout");
        _assertOthersSeeNothing(others);

        _freshAdapter();
        _toCoreSubmitted(0, A);
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "sanity: the vault sees the visible forward");
        _assertOthersSeeNothing(others);
    }

    function test_delivered_idleAdapterShowsZero() public view {
        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_whypePayoutCountsOnceAndExactly() public {
        uint256 surplus = 2 ether + 7;
        _toEvmSubmitted(300_000, surplus, A);
        _setCore(300_000); // debit visible

        // the delivery sits in the adapter as native HYPE but nothing is paid yet
        vm.deal(address(adapter), surplus + A_WEI);
        assertEq(adapter.balanceOf(address(vault)), 0, "nothing counts before the payout");

        vm.prank(operator);
        adapter.finalize();
        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "exactly aEvm, not the surplus");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
        assertEq(address(adapter).balance, surplus);

        // no other call adds it again
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
    }

    function test_delivered_whypePayoutBeforeTheDebitIsCountedOnceAcrossTheLaterCompletion() public {
        uint64 reserve = 10 * A;
        _toEvmSubmitted(reserve, 0, A);
        vm.deal(address(adapter), A_WEI); // a donor funds the delivery before the bridge-out is applied

        vm.prank(operator);
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "counted at the payout");
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid));

        // the late debit becomes visible: the completion records nothing more
        _setCore(reserve);
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);

        // nor does the lazy completion by the next start
        _toEvmSubmitted(reserve, 0, A);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), 2 * A_WEI);
        _setCore(reserve);
        _startToEvm(A);
        assertEq(adapter.balanceOf(address(vault)), 2 * A_WEI, "settling the paid transfer adds nothing");
    }

    function test_delivered_forwardCountsFromTheVisibleDebitThroughTheViewAndAfterCompletionFromStorage() public {
        uint64 reserve = 300_000;
        _toCoreSubmitted(reserve, A); // the forward is sent, the HyperCore balance is B + a: debit not visible

        assertEq(adapter.balanceOf(address(vault)), 0, "zero before the debit is visible");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);

        _setCore(reserve); // HyperCore applied the forward
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "the view counts the visible debit");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0, "nothing is stored yet");
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));

        vm.prank(operator);
        adapter.finalize(); // records the completion
        _assertIdleState();
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "same value after the completion");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI, "now stored");

        // after the completion the value comes from storage: later HyperCore balances do not move it
        _setCore(reserve + 10 * A);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
    }

    function test_delivered_forwardIsRecordedByTheNextStartWithTheSameValue() public {
        _toCoreSubmitted(0, A);
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        _prepareToCore(2 * A);
        vm.prank(address(vault));
        adapter.startToCore(2 * A);

        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI, "the lazy completion stored the same value");
    }

    function test_delivered_maskingDonationBeforeCompletionRemovesTheViewAndAfterCompletionDoesNot() public {
        uint64 reserve = 300_000;
        _toCoreSubmitted(reserve, A);
        _setCore(reserve);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        // a donation of at least `a` to the adapter's HyperCore account hides the debit before the completion
        _setCore(reserve + A);
        assertEq(adapter.balanceOf(address(vault)), 0, "pinned: the donation takes the visible debit back");
        assertFalse(adapter.isIdle());

        // the donor's funds are gone again or the completion is recorded in time
        _setCore(reserve);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        vm.prank(operator);
        adapter.finalize();

        _setCore(reserve + A);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "after the completion a donation changes nothing");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_sweepToVaultNeverCounts() public {
        vm.deal(address(adapter), 3 ether);
        _deliverWhypeToAdapter(2 ether);

        vm.prank(operator);
        adapter.sweepToVault();

        assertEq(whype.balanceOf(address(vault)), 5 ether);
        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_sweepCoreSetsTheMarkerOnlyWhileTheSweepIsOpenAndNeverCounts() public {
        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 0, "no marker at rest");

        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);
        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 1, "the marker is set while the sweep is open");
        assertEq(adapter.balanceOf(address(vault)), 0);

        _setCore(3 * A); // the sweep is applied: the debit is visible, as for a forward
        assertEq(adapter.balanceOf(address(vault)), 0, "a visible sweep debit is not a delivery");
        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 1);

        vm.prank(operator);
        adapter.finalize(); // records the completion and clears the marker
        _assertIdleState();
        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 0, "the completion clears the marker");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
        assertEq(adapter.balanceOf(address(vault)), 0);

        // a normal forward after the sweep counts again: the marker does not linger
        _toCoreSubmitted(3 * A, A);
        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 0, "a forward never sets the marker");
        _setCore(3 * A);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
    }

    function test_delivered_sweepCoreCompletionByTheNextStartClearsTheMarkerWithoutCounting() public {
        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);
        _setCore(3 * A); // the sweep is applied
        _startToEvm(A);

        assertEq(_slot(SLOT_CORE_SWEEP_MARKER), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
        assertEq(adapter.balanceOf(address(vault)), 0);
    }

    function test_delivered_abandonNeverCounts() public {
        _setCore(0);
        _startToCore(A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();
        assertEq(adapter.balanceOf(address(vault)), 0);

        _setCore(0);
        _startToEvm(A);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        adapter.abandon();
        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_donationsNeverCount() public {
        vm.deal(address(adapter), 4 ether);
        _deliverWhypeToAdapter(1 ether);
        _setCore(7 * A);
        assertEq(adapter.balanceOf(address(vault)), 0);

        // and while a transfer waits for its credit
        _startToCore(A);
        _setCore(7 * A + A / 2);
        vm.deal(address(adapter), 9 ether);
        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_rescuesNeverCountAndLeaveTheStoredCounterAlone() public {
        // an earlier forward is recorded
        _toCoreSubmitted(0, A);
        _setCore(0);
        vm.prank(operator);
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        vm.deal(address(adapter), 1 ether);
        _deliverWhypeToAdapter(2 ether);
        _requestRescueAndWait();

        vm.prank(rescueOwner);
        adapter.rescueToVault(address(whype));
        assertEq(whype.balanceOf(address(vault)), 3 ether, "the rescue moved native and WHYPE to the vault");
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "an EVM rescue does not count");

        vm.prank(rescueOwner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "a Core rescue does not count");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_rescuesNeverCountOnAnIdleAdapter() public {
        _deliverWhypeToAdapter(2 ether);
        _requestRescueAndWait();

        vm.prank(rescueOwner);
        adapter.rescueToVault(address(whype));
        vm.prank(rescueOwner);
        adapter.rescueCoreToVault(HYPE_INDEX, A);

        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_afterRetirementTheCoreDebitIsNotReadAsADelivery() public {
        _toCoreSubmitted(0, A);
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "before the retirement the visible debit counts");

        _retireAdapter();
        assertEq(adapter.balanceOf(address(vault)), 0, "after it the debit may come from the rescue");

        vm.prank(operator);
        adapter.finalize(); // the completion is recorded without a delivery
        _assertIdleState();
        assertEq(adapter.balanceOf(address(vault)), 0);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);
    }

    function test_delivered_afterRetirementAWhypePayoutStillCounts() public {
        _toEvmSubmitted(10 * A, 0, A);
        _retireAdapter();
        assertEq(adapter.balanceOf(address(vault)), 0);

        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay));
        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_lostDeliveryTopUpPayoutCounts() public {
        uint64 reserve = 300_000;
        _toEvmSubmitted(reserve, 0, A);
        _setCore(reserve); // the bridge-out was applied, its delivery arrived short
        vm.deal(address(adapter), A_WEI - 5);

        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), 0, "a short delivery counts nothing");

        // anyone tops up the missing native HYPE
        vm.deal(donor, 5);
        vm.prank(donor);
        (bool sent, ) = address(adapter).call{value: 5}("");
        assertTrue(sent);

        vm.prank(operator);
        adapter.finalize();
        assertEq(whype.balanceOf(address(vault)), A_WEI);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "the payout after the top-up counts exactly aEvm");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_transfersSumInBothDirections() public {
        uint64 reserve = 300_000;
        uint256 expected;

        // WHYPE payout
        _toEvmSubmitted(reserve, 0, A);
        _setCore(reserve);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        expected += A_WEI;
        assertEq(adapter.balanceOf(address(vault)), expected);

        // forward of another size
        uint64 second = 2 * A;
        _toCoreSubmitted(reserve, second);
        assertEq(adapter.balanceOf(address(vault)), expected, "not yet visible");
        _setCore(reserve);
        expected += uint256(second) * 1e10;
        assertEq(adapter.balanceOf(address(vault)), expected, "visible debit adds on top of the stored sum");
        vm.prank(operator);
        adapter.finalize();
        assertEq(adapter.balanceOf(address(vault)), expected);

        // another payout
        _toEvmSubmitted(reserve, 0, A);
        _setCore(reserve);
        vm.deal(address(adapter), A_WEI);
        vm.prank(operator);
        adapter.finalize();
        expected += A_WEI;
        assertEq(adapter.balanceOf(address(vault)), expected);
        assertEq(_slot(SLOT_DELIVERED_COUNTER), expected);
    }

    function test_delivered_afterAResubmissionTheVisibleDebitCountsWithoutWaitingForTheQuietDelay() public {
        _toCoreSubmitted(0, A);
        _passRetryGate();
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit));

        assertEq(adapter.balanceOf(address(vault)), 0, "debit not visible yet");
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "the view does not wait for the quiet delay");
        assertFalse(adapter.isIdle(), "the adapter is busy through the quiet delay, as before");
    }

    function test_delivered_afterAResubmissionTheDeliveryIsProvisionalDuringTheQuietPeriod() public {
        _toCoreSubmitted(0, A);
        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // resubmission
        uint256 resubmittedAt = block.timestamp;
        uint256 actions = writer.actionsLength();

        _setCore(0); // the debit is visible
        assertEq(adapter.balanceOf(address(vault)), A_WEI, "the view shows the delivery");

        // finalize cannot record it before the quiet period ends and stores nothing
        vm.warp(resubmittedAt + 3599);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0, "nothing persisted");
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        assertEq(writer.actionsLength(), actions, "and sends nothing");
        assertFalse(adapter.isIdle());

        // a masking donation before the record is latched removes the provisional delivery
        _setCore(A);
        assertEq(adapter.balanceOf(address(vault)), 0, "the donation takes the provisional delivery back");
        assertEq(_slot(SLOT_DELIVERED_COUNTER), 0);

        // the donated funds leave again: the delivery shows again
        _setCore(0);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
    }

    function test_delivered_afterAResubmissionFinalizePersistsTheDeliveryOnceTheQuietPeriodHasPassed() public {
        _toCoreSubmitted(0, A);
        _passRetryGate();
        vm.prank(operator);
        adapter.finalize(); // resubmission
        uint256 resubmittedAt = block.timestamp;
        _setCore(0);

        vm.warp(resubmittedAt + 3600);
        assertTrue(adapter.isIdle());
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.None));
        _assertIdleState();
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI, "persisted");
        assertEq(adapter.balanceOf(address(vault)), A_WEI);

        // persisted once, and a donation can no longer take it back
        _setCore(A);
        assertEq(adapter.balanceOf(address(vault)), A_WEI);
        vm.prank(operator);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_withoutAResubmissionFinalizeRecordsTheDeliveryAtOnce() public {
        // contrast with the quiet period: the normal route records the delivery at once
        _toCoreSubmitted(0, A);
        _setCore(0);
        vm.prank(operator);
        adapter.finalize();
        assertEq(_slot(SLOT_DELIVERED_COUNTER), A_WEI);
    }

    function test_delivered_coreReadsHappenOnlyInTheSubmittedForwardPhase() public {
        bytes memory failed = abi.encodeWithSelector(
            HyperCoreLib.HyperCorePrecompileFailed.selector,
            SPOT_BALANCE_PRECOMPILE
        );

        // idle: no read
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        assertEq(adapter.balanceOf(address(vault)), 0);
        core.setFail(SPOT_BALANCE_PRECOMPILE, false);

        // the four phases that are not the submitted forward
        IHyperCoreHypeBridgeAdapter.Phase[4] memory phases = [
            IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid
        ];
        for (uint256 i; i < phases.length; ++i) {
            _freshAdapter();
            _driveToPhase(phases[i]);
            uint256 expected = phases[i] == IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid ? A_WEI : 0;
            core.setFail(SPOT_BALANCE_PRECOMPILE, true);
            assertEq(adapter.balanceOf(address(vault)), expected, "no HyperCore read outside the forward phase");
            core.setFail(SPOT_BALANCE_PRECOMPILE, false);
        }

        // an open Core sweep: no read
        _freshAdapter();
        _setCore(5 * A);
        vm.prank(operator);
        adapter.sweepCoreToVault(2 * A);
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        assertEq(adapter.balanceOf(address(vault)), 0);
        core.setFail(SPOT_BALANCE_PRECOMPILE, false);

        // a retired adapter: no read
        _freshAdapter();
        _toCoreSubmitted(0, A);
        _retireAdapter();
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        assertEq(adapter.balanceOf(address(vault)), 0);
        core.setFail(SPOT_BALANCE_PRECOMPILE, false);

        // another account never reads, in the forward phase either
        _freshAdapter();
        _toCoreSubmitted(0, A);
        core.setFail(SPOT_BALANCE_PRECOMPILE, true);
        assertEq(adapter.balanceOf(stranger), 0);

        // the submitted forward of the vault reads and fails with the precompile
        vm.expectRevert(failed);
        adapter.balanceOf(address(vault));

        // the view reads only the balance, never the L1 block number
        core.setFail(SPOT_BALANCE_PRECOMPILE, false);
        core.setFail(L1_BLOCK_PRECOMPILE, true);
        assertEq(adapter.balanceOf(address(vault)), 0);
    }

    // Helpers of the delivered-counter group

    address internal rescueOwner = makeAddr("rescueOwner");

    function _slot(uint256 index_) internal view returns (uint256) {
        return uint256(vm.load(address(adapter), bytes32(index_)));
    }

    function _assertOthersSeeNothing(address[6] memory others_) internal view {
        for (uint256 i; i < others_.length; ++i) {
            assertEq(adapter.balanceOf(others_[i]), 0, "only the vault has a balance");
        }
    }

    /// @dev An owner opens a rescue request and the seven days pass
    function _requestRescueAndWait() internal {
        accessManager.grantRole(Roles.OWNER_ROLE, rescueOwner, 0);
        vm.prank(rescueOwner);
        adapter.requestRescue();
        vm.warp(block.timestamp + adapter.RESCUE_DELAY_SECONDS());
    }

    /// @dev The first Core rescue retires the adapter for good; the request stays open
    function _retireAdapter() internal {
        _requestRescueAndWait();
        vm.prank(rescueOwner);
        adapter.rescueCoreToVault(HYPE_INDEX, 1);
        assertTrue(adapter.getRescueState().retired);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _operatorCalls() internal view returns (bytes[4] memory calls_) {
        calls_[0] = abi.encodeCall(adapter.finalize, ());
        calls_[1] = abi.encodeCall(adapter.abandon, ());
        calls_[2] = abi.encodeCall(adapter.sweepToVault, ());
        calls_[3] = abi.encodeCall(adapter.sweepCoreToVault, (A));
    }

    function _freshAdapter() internal {
        adapter = new HyperCoreHypeBridgeAdapter(address(vault), address(whype), HYPE_INDEX);
    }

    function _setCore(uint64 total_) internal {
        _setCoreWithHold(total_, 0);
    }

    function _setCoreWithHold(uint64 total_, uint64 hold_) internal {
        core.setSpotBalance(
            address(adapter),
            HYPE_INDEX,
            HyperCoreMockState.SpotBalance({total: total_, hold: hold_, entryNtl: 0})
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
        _prepareToCore(amount_);
        vm.prank(address(vault));
        adapter.startToCore(amount_);
    }

    /// @dev The WHYPE transfer to the adapter that precedes `startToCore`, without the start itself
    function _prepareToCore(uint64 amount_) internal {
        uint256 amountWei = uint256(amount_) * 1e10;
        vm.deal(address(vault), amountWei);
        vm.startPrank(address(vault));
        whype.deposit{value: amountWei}();
        whype.transfer(address(adapter), amountWei);
        vm.stopPrank();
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

    function _driveToPhase(IHyperCoreHypeBridgeAdapter.Phase phase_) internal {
        if (phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit) {
            _setCore(0);
            _startToCore(A);
        } else if (phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted) {
            _toCoreSubmitted(0, A);
        } else if (phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit) {
            _setCore(0);
            _startToEvm(A);
        } else if (phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted) {
            _toEvmSubmitted(0, 0, A);
        } else if (phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid) {
            _toEvmSubmitted(10 * A, 0, A);
            vm.deal(address(adapter), A_WEI);
            vm.prank(operator);
            adapter.finalize();
        }
    }

    function _passRetryGate() internal {
        vm.warp(block.timestamp + 10);
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
    }

    /// @dev Runs a fresh adapter to a resubmission and returns the amount of the resubmitted action
    function _resubmitAmountToCore(uint64 amount_, uint64 reserve_, uint64 total_) internal returns (uint64 x_) {
        _freshAdapter();
        _toCoreSubmitted(reserve_, amount_);
        _setCore(total_);
        _passRetryGate();
        uint256 before = writer.actionsLength();
        vm.prank(operator);
        IHyperCoreHypeBridgeAdapter.Step step = adapter.finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit));
        assertEq(writer.actionsLength(), before + 1);
        (address destination, , uint64 sent) = _decodeAction(before);
        assertEq(destination, address(vault));
        x_ = sent;
    }

    function _decodeAction(uint256 index_) internal view returns (address destination_, uint64 token_, uint64 amount_) {
        bytes memory raw = writer.actionAt(index_);
        (uint8 version, uint24 actionId, bytes memory payload) = writer.decodeHeader(raw);
        assertEq(version, 1, "action version");
        assertEq(actionId, 6, "spotSend action id");
        (destination_, token_, amount_) = abi.decode(payload, (address, uint64, uint64));
        assertEq(token_, HYPE_INDEX, "token index");
    }

    /// @dev Asserts the recorded action is exactly `spotSend(destination, HYPE, amount)`, by decoding and by bytes
    function _assertSpotSend(uint256 index_, address destination_, uint64 amount_) internal view {
        (address destination, uint64 token, uint64 amount) = _decodeAction(index_);
        assertEq(destination, destination_, "spotSend destination");
        assertEq(token, HYPE_INDEX, "spotSend token");
        assertEq(amount, amount_, "spotSend amount");
        assertEq(
            writer.actionAt(index_),
            abi.encodePacked(bytes1(0x01), bytes3(0x000006), abi.encode(destination_, HYPE_INDEX, amount_)),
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

    function _assertNotIdleState(IHyperCoreHypeBridgeAdapter.Phase phase_) internal view {
        assertEq(uint8(adapter.getTransfer().phase), uint8(phase_));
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

    function _sweepExceeds() internal pure returns (bytes4) {
        return IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterSweepExceedsBalance.selector;
    }
}
