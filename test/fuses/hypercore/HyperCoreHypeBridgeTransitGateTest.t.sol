// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCoreCapitalFlowGatesLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatesLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @title HyperCoreHypeBridgeTransitGateTest
/// @notice The transit gate of the HYPE bridge on a real vault: while the adapter holds the amount of an open transfer,
///         outside the vault value, deposits and withdrawals are refused, also after the transfer timeout. Covers the
///         regression (a deposit after the timeout bought a part of the amount in transit), the closing steps open to
///         anyone, and every way out of a transfer that cannot move forward: the operator's resubmission and
///         `abandon()`, the owner's `releaseTransit()`.
contract HyperCoreHypeBridgeTransitGateTest is HyperCoreHypeBridgeFlowTestBase {
    uint256 internal constant WHYPE_START = 5e18;
    /// @dev Window of the record plus the default transfer timeout.
    uint256 internal constant TIMEOUT_PASS = 601;
    uint64 internal constant GATE_CORE_HYPE = 1_000e8;
    uint64 internal constant GATE_TRANSFER = 900e8;
    uint256 internal constant GATE_TRANSFER_EVM = 900e18;

    address internal _stranger = makeAddr("STRANGER_WITHOUT_ROLES");

    function _depositAs(address account_, uint256 assets_) internal returns (uint256 shares) {
        _usdc.mint(account_, assets_);
        vm.startPrank(account_);
        _usdc.approve(address(_vault), assets_);
        shares = _vault.deposit(assets_, account_);
        vm.stopPrank();
    }

    /// @dev Passes the default transfer timeout and a Core block.
    function _passTransferTimeout() internal {
        vm.warp(block.timestamp + TIMEOUT_PASS);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
    }

    /// @dev The simulator stops reverting on an action HyperCore would reject, so a test can drop one.
    function _allowRejectedActions() internal {
        CoreSimulatorLib.setRevertOnFailure(false);
    }

    function _expectTransitRefusal() internal {
        vm.expectPartialRevert(HyperCoreCapitalFlowGatesLib.HyperCoreHypeBridgeTransferInTransit.selector);
    }

    function _stageExitAndPassTheTimeout() internal {
        _exitBridge(GATE_TRANSFER);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted), "payout missing");
        _passTransferTimeout();
    }

    /// @notice The state of the PoC: after the timeout no flow is priced on the value that lacks `A`; anyone closes
    ///         the transfer; the same deposit and redeem then gain nothing.
    function testFlowsStayClosedAfterTheTimeoutUntilAnyoneClosesTheTransfer() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        uint256 victimBefore = _vault.previewRedeem(_vault.balanceOf(_user));

        _stageExitAndPassTheTimeout();
        uint256 navLowered = _refreshAndTotalAssets();
        assertFalse(_isPending(), "the pending record no longer guards the transfer");
        assertEq(navLowered, navBefore - _hypeUsd6(GATE_TRANSFER), "the stored value still lacks A");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isTransferInTransit(), "in transit");

        // deposit and redeem are refused
        _usdc.mint(_secondUser, 1e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1e6);
        _expectTransitRefusal();
        _vault.deposit(1e6, _secondUser);
        vm.stopPrank();

        uint256 shares = _vault.balanceOf(_user);
        vm.prank(_user);
        _expectTransitRefusal();
        _vault.redeem(shares, _user, _user);

        // an address without any role runs the missing closing step
        vm.prank(_stranger);
        IHyperCoreHypeBridgeAdapter.Step step = IHyperCoreHypeBridgeAdapter(_adapter()).finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "the stranger paid the vault");
        assertFalse(IHyperCoreHypeBridgeAdapter(_adapter()).isTransferInTransit(), "delivered");
        assertEq(_whype.balanceOf(_stranger), 0, "nothing went to the caller");

        // flows are back on the full value: the PoC deposit gains nothing
        uint256 paid = 9 * navBefore;
        _depositAs(_secondUser, paid);
        assertEq(_vault.totalAssets(), navBefore + paid, "priced on the full value");
        uint256 attackerShares = _vault.balanceOf(_secondUser);
        vm.prank(_secondUser);
        uint256 received = _vault.redeem(attackerShares, _secondUser, _secondUser);

        assertLe(received, paid, "no gain");
        assertApproxEqAbs(
            _vault.previewRedeem(_vault.balanceOf(_user)),
            victimBefore,
            10,
            "the holder keeps its value"
        );
    }

    /// @notice Toward HyperCore: the amount waits on the adapter's HyperCore account past the timeout; flows stay
    ///         closed until anyone forwards it to the vault.
    function testTowardHyperCoreFlowsStayClosedUntilAnyoneForwards() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();

        _enterBridge(1e18);
        CoreSimulatorLib.nextBlock();
        _passTransferTimeout();
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit),
            "not forwarded"
        );

        _usdc.mint(_secondUser, 1e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1e6);
        _expectTransitRefusal();
        _vault.deposit(1e6, _secondUser);
        vm.stopPrank();

        vm.prank(_stranger);
        IHyperCoreHypeBridgeAdapter.Step step = IHyperCoreHypeBridgeAdapter(_adapter()).finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "the stranger forwarded");
        CoreSimulatorLib.nextBlock();

        vm.prank(_secondUser);
        _vault.deposit(1e6, _secondUser);
        assertEq(_vault.totalAssets(), navBefore + 1e6, "priced on the full value");
    }

    /// @notice What stays with the operator: a call with nothing to close, and `abandon()`.
    function testAStrangerCanOnlyRunClosingSteps() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        _refreshAndTotalAssets();
        address adapter = _adapter();

        // idle
        vm.prank(_stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                _stranger
            )
        );
        IHyperCoreHypeBridgeAdapter(adapter).finalize();

        // the vault's send is not applied yet: the step is Wait
        _exitBridge(GATE_TRANSFER);
        assertEq(uint8(IHyperCoreHypeBridgeAdapter(adapter).nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));
        assertFalse(IHyperCoreHypeBridgeAdapter(adapter).isTransferInTransit(), "the HYPE has not left the vault");
        vm.prank(_stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                _stranger
            )
        );
        IHyperCoreHypeBridgeAdapter(adapter).finalize();

        vm.prank(_stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                _stranger
            )
        );
        IHyperCoreHypeBridgeAdapter(adapter).abandon();
    }

    /// @notice The owner rescue moves the HYPE to the vault but does not open the gate by itself; the requester's
    ///         `releaseTransit()` does, and only after the rescue delay.
    function testOwnerReleaseOpensTheGateAfterTheRescue() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _stageExitAndPassTheTimeout();

        // no request: nobody releases
        vm.prank(_owner);
        vm.expectRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector);
        adapter.releaseTransit();

        _requestRescue();
        vm.prank(_owner);
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueTooEarly.selector);
        adapter.releaseTransit();

        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();

        // the operator (this contract) and a stranger are not the owner
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector);
        adapter.releaseTransit();
        vm.prank(_stranger);
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector);
        adapter.releaseTransit();

        _rescueToVault(address(_whype));
        assertTrue(adapter.isTransferInTransit(), "the rescue alone does not open the gate");
        _usdc.mint(_secondUser, 1e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1e6);
        _expectTransitRefusal();
        _vault.deposit(1e6, _secondUser);
        vm.stopPrank();

        vm.prank(_owner);
        adapter.releaseTransit();
        assertFalse(adapter.isTransferInTransit(), "released by the owner");

        _refreshMarkets();
        vm.prank(_secondUser);
        _vault.deposit(1e6, _secondUser);
        assertEq(_vault.totalAssets(), navBefore + 1e6, "the rescued amount is counted");
    }

    /// @notice With no open transfer there is nothing to release.
    function testReleaseWithNoOpenTransferIsRefused() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _requestRescue();
        vm.warp(block.timestamp + 7 days);
        vm.prank(_owner);
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector);
        adapter.releaseTransit();
    }

    /// @notice A new transfer clears the release: the gate works again for the next transfer.
    function testANewTransferClearsTheRelease() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _stageExitAndPassTheTimeout();
        _requestRescue();
        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        vm.prank(_owner);
        adapter.releaseTransit();
        _cancelRescue();

        // the first transfer is closed in the ordinary way
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "paid");
        CoreSimulatorLib.nextBlock();
        _refreshMarkets();
        assertTrue(adapter.isIdle(), "free");

        // the next transfer is gated again
        _exitBridge(1e8);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        _passTransferTimeout();
        assertTrue(adapter.isTransferInTransit(), "the release does not carry over");
        _usdc.mint(_secondUser, 1e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1e6);
        _expectTransitRefusal();
        _vault.deposit(1e6, _secondUser);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // ways out of a transfer that cannot move forward
    // ------------------------------------------------------------------

    function _tryDeposit(bool expectRefusal_) internal {
        _usdc.mint(_secondUser, 1e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1e6);
        if (expectRefusal_) {
            vm.expectPartialRevert(HyperCoreCapitalFlowGatesLib.HyperCoreHypeBridgeTransferInTransit.selector);
        }
        _vault.deposit(1e6, _secondUser);
        vm.stopPrank();
    }

    function _expectNotOperator() internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector,
                _stranger
            )
        );
    }

    /// @notice Toward HyperCore, the credit never arrives. Way out: the operator's `abandon()` after one hour.
    function testCreditTowardHyperCoreNeverArrives() public {
        _seedWhype(GATE_TRANSFER_EVM);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        uint256 started = block.timestamp;
        _enterBridge(GATE_TRANSFER_EVM);
        CoreSimulatorLib.nextBlock();
        // the credit is lost: the adapter's HyperCore balance is back at the reserve
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, ADAPTER_RESERVE_WEI);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "nothing to forward");

        _passTransferTimeout();
        assertTrue(adapter.isTransferInTransit(), "gate closed after the timeout");
        _tryDeposit(true);

        vm.prank(_stranger);
        _expectNotOperator();
        adapter.finalize();
        vm.prank(_stranger);
        _expectNotOperator();
        adapter.abandon();

        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector);
        adapter.abandon();

        vm.warp(started + 3600);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _tryDeposit(true);
        adapter.abandon();
        assertFalse(adapter.isTransferInTransit(), "the operator's abandon opened the gate");

        _refreshMarkets();
        _tryDeposit(false);
        assertEq(_vault.totalAssets(), navBefore - _hypeUsd6(GATE_TRANSFER) + 1e6, "priced without the lost amount");
    }

    /// @dev Toward HyperEVM, bridge-out sent and debited on HyperCore; the native delivery is removed again
    function _stageLostDelivery() internal returns (IHyperCoreHypeBridgeAdapter adapter, uint256 submittedAt) {
        adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        uint256 nativeBefore = address(adapter).balance;
        _exitBridge(GATE_TRANSFER);
        CoreSimulatorLib.nextBlock();
        // the bridge-out is sent later than the start: the quiet delay must run from the last action
        vm.warp(block.timestamp + 30);
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        submittedAt = block.timestamp;
        CoreSimulatorLib.nextBlock();
        vm.deal(address(adapter), nativeBefore);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "nothing to pay");
    }

    /// @notice Toward HyperEVM, the debit is visible and the native delivery never arrives. Way out: the operator's
    ///         `abandon()` one hour after the bridge-out was sent.
    function testDeliveryTowardHyperEvmNeverArrives() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        (IHyperCoreHypeBridgeAdapter adapter, uint256 submittedAt) = _stageLostDelivery();

        _passTransferTimeout();
        _tryDeposit(true);

        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector);
        adapter.finalize();
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector);
        adapter.abandon();

        vm.warp(submittedAt + 3600 - 1);
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector);
        adapter.abandon();

        vm.warp(submittedAt + 3600);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        vm.prank(_stranger);
        _expectNotOperator();
        adapter.abandon();
        _tryDeposit(true);

        adapter.abandon();
        assertFalse(adapter.isTransferInTransit(), "the operator's abandon opened the gate");
        assertTrue(adapter.isIdle(), "the adapter is free for the next transfer");

        _refreshMarkets();
        uint256 navAfter = _vault.totalAssets();
        _tryDeposit(false);
        assertApproxEqAbs(navAfter, navBefore - _hypeUsd6(GATE_TRANSFER), 10, "priced without the lost amount");
    }

    /// @notice `abandon()` in `ToEvmSubmitted` is refused while the amount is still with the adapter: the delivery
    ///         arrived (anyone pays the vault), or the bridge-out was dropped (the operator resubmits).
    function testAbandonIsRefusedWhileTheAdapterHoldsTheAmount() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _exitBridge(GATE_TRANSFER);
        CoreSimulatorLib.nextBlock();
        uint256 snapshot = vm.snapshotState();

        // delivered
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        vm.warp(block.timestamp + 3600);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonDeliveryArrived.selector);
        adapter.abandon();
        _tryDeposit(true);
        vm.prank(_stranger);
        assertEq(
            uint8(adapter.finalize()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay),
            "anyone pays the vault"
        );

        // bridge-out dropped: the amount is on the adapter's HyperCore account
        vm.revertToState(snapshot);
        _allowRejectedActions();
        uint256 adapterCore = _adapterCoreWei();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, 0);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, uint64(adapterCore));
        vm.warp(block.timestamp + 3600);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonCreditArrived.selector);
        adapter.abandon();
        _tryDeposit(true);
    }

    /// @notice `abandon()` stays refused once the adapter's forward to the vault was sent (`ToCoreSubmitted`): that
    ///         transfer is completed or resubmitted, never given up.
    function testAbandonIsRefusedAfterTheForwardToTheVault() public {
        _seedWhype(GATE_TRANSFER_EVM);
        _giveCoreHype(GATE_CORE_HYPE);
        _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _enterBridge(GATE_TRANSFER_EVM);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward sent");
        CoreSimulatorLib.nextBlock();
        vm.warp(block.timestamp + 3600);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonNotAllowed.selector,
                IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted
            )
        );
        adapter.abandon();
    }

    /// @notice The owner's way out when no operator acts: `releaseTransit()` after the 7-day rescue delay, with an
    ///         empty adapter and without retiring it.
    function testOwnerReleaseWithAnEmptyAdapter() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        (IHyperCoreHypeBridgeAdapter adapter, ) = _stageLostDelivery();

        _requestRescue();
        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _tryDeposit(true);

        vm.prank(_owner);
        adapter.releaseTransit();
        assertFalse(adapter.isTransferInTransit(), "released");
        assertFalse(adapter.getRescueState().retired, "the adapter is not retired");

        _refreshMarkets();
        uint256 navAfter = _vault.totalAssets();
        _tryDeposit(false);
        assertApproxEqAbs(navAfter, navBefore - _hypeUsd6(GATE_TRANSFER), 10, "priced without the lost amount");
    }

    /// @notice What the one-hour assumption leaves open: a delivery that arrives after `abandon()` is outside the vault
    ///         value with the gate open, until the operator sweeps it. Same residual as the existing `abandon()`.
    function testLateDeliveryAfterAbandonIsOutsideTheValueUntilSwept() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        (IHyperCoreHypeBridgeAdapter adapter, uint256 submittedAt) = _stageLostDelivery();

        vm.warp(submittedAt + 3600);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        adapter.abandon();

        // the delivery arrives after all
        vm.deal(address(adapter), address(adapter).balance + uint256(GATE_TRANSFER) * 1e10);
        _refreshMarkets();
        assertFalse(adapter.isTransferInTransit(), "gate open");
        assertApproxEqAbs(
            _vault.totalAssets(),
            navBefore - _hypeUsd6(GATE_TRANSFER),
            10,
            "the late delivery is not counted"
        );

        adapter.sweepToVault();
        _refreshMarkets();
        assertApproxEqAbs(_vault.totalAssets(), navBefore, 10, "counted after the operator's sweep");
    }

    /// @notice Toward HyperCore, the adapter's forward is dropped by HyperCore. Way out: the operator's resubmission;
    ///         a stranger cannot run it. The gate opens as soon as the debit is visible, not after the quiet hour.
    function testAdapterActionDropped() public {
        _allowRejectedActions();
        _seedWhype(GATE_TRANSFER_EVM);
        _giveCoreHype(GATE_CORE_HYPE);
        uint256 navBefore = _refreshAndTotalAssets();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _enterBridge(GATE_TRANSFER_EVM);
        CoreSimulatorLib.nextBlock();
        uint256 adapterCore = _adapterCoreWei();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward sent");
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, 0);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, uint64(adapterCore));
        assertEq(_hypeWei(), GATE_CORE_HYPE, "the forward was dropped");

        _passTransferTimeout();
        _tryDeposit(true);
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit), "a resubmission is due");

        vm.prank(_stranger);
        _expectNotOperator();
        adapter.finalize();
        _tryDeposit(true);

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit), "operator resubmitted");
        CoreSimulatorLib.nextBlock();
        assertFalse(adapter.isTransferInTransit(), "gate open once the debit is visible");
        assertFalse(adapter.isIdle(), "the adapter itself stays busy for the quiet hour");

        _refreshMarkets();
        _tryDeposit(false);
        assertEq(_vault.totalAssets(), navBefore + 1e6, "priced on the full value");
    }
}
