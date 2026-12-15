// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCoreHypeBridgeFuse} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @notice The maintenance account of the rescue runbook: one contract that holds the roles of the maintenance
///         sequence and runs a list of calls in one transaction. A failing call reverts the whole transaction with
///         the data of the failure, so a vault that was reopened by the first call is closed again.
contract HyperCoreHypeBridgeRescueMaintenanceBatch {
    struct Step {
        address target;
        bytes data;
    }

    address public immutable OPERATOR;

    error HyperCoreHypeBridgeRescueMaintenanceBatchCallerNotOperator(address caller);

    constructor(address operator_) {
        OPERATOR = operator_;
    }

    function run(Step[] calldata steps_) external {
        if (msg.sender != OPERATOR) {
            revert HyperCoreHypeBridgeRescueMaintenanceBatchCallerNotOperator(msg.sender);
        }
        for (uint256 i; i < steps_.length; ++i) {
            (bool success, bytes memory result) = steps_[i].target.call(steps_[i].data);
            if (!success) {
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
        }
    }
}

/// @notice Rescue of the HYPE bridge adapter through a real factory vault on the offline HyperCore simulator: the
///         owner takes the funds of a transfer that cannot be closed back to the vault, and the maintenance sequence
///         (one transaction of an account that holds the guardian, refresh and fuse manager roles of the real
///         access manager) brings the stored value of the vault back to the truth.
/// @dev Three things are kept apart in every scenario, because they change at different moments:
///      1. the record is ELIGIBLE to close: its timeout has passed (`actionSettled` of the pending reader);
///      2. the record is LATCHED: a pre-hook ran and cleared it (the vault storage holds no record);
///      3. the STORED value of markets 55 and 7 is written only by a refresh.
///      Values are compared with balances read from the simulator and the token (`_expectedReportedUsd6`), never with
///      valuation code, next to a ledger of HYPE that changes only by fees (`_ledgerCoreWei`). An adapter that
///      cannot read HyperCore is modelled by a reverting `0x801` read for the adapter address only: the reads of the
///      vault keep working. The mock is switched on only around the adapter calls under test, because it would break
///      the reads of the test itself.
///      Facts the tests rely on:
///      - the default transfer timeout is 600 s after the window of the record;
///      - the adapter reads no HyperCore precompile in `requestRescue`, `cancelRescue` and the two rescue functions;
///      - the first rescue on HyperCore retires the adapter for good;
///      - a rescue never counts as a delivery, so the record of the vault never closes through it.
contract HyperCoreHypeBridgeRescueFlowTest is HyperCoreHypeBridgeFlowTestBase {
    /// @dev HYPE on the Core account of the vault at the start of most tests (100 HYPE).
    uint64 internal constant HYPE_START = 100e8;
    /// @dev WHYPE already on the vault before a transfer (5 HYPE).
    uint256 internal constant WHYPE_START = 5e18;
    /// @dev 40 HYPE moved to HyperEVM, in HyperCore units and in wei.
    uint64 internal constant ROUTE_CORE_WEI = 40e8;
    uint256 internal constant ROUTE_EVM_WEI = 40e18;
    /// @dev Passes the default transfer timeout (600 s after a window of 2 s) with a margin.
    uint256 internal constant TIMEOUT_PASS = 700;
    uint256 internal constant QUIET_PASS = 3600;
    uint256 internal constant NONCE_SLOT_OFFSET = 5;
    address internal constant SPOT_BALANCE_PRECOMPILE = address(0x801);
    /// @dev Smallest amount a Core sweep accepts (0.01 HYPE).
    uint64 internal constant MIN_SWEEP_WEI = 1e6;
    uint256 internal constant RAISED_NAV_JUMP_BPS = 20_000;
    uint256 internal constant DEFAULT_NAV_JUMP_BPS = 5_000;

    address internal _guardian = makeAddr("GUARDIAN");
    HyperCorePendingReader internal _reader;
    HyperCoreHypeBridgeRescueMaintenanceBatch internal _batch;
    /// @dev The true value of the HYPE position before the incident, and the HYPE ledger before the incident.
    uint256 internal _value0;
    uint256 internal _ledger0;

    function setUp() public override {
        super.setUp();
        _reader = new HyperCorePendingReader();
        _batch = new HyperCoreHypeBridgeRescueMaintenanceBatch(_owner);
        vm.prank(_owner);
        _accessManager.grantRole(Roles.GUARDIAN_ROLE, _guardian, 0);
    }

    // ------------------------------------------------------------------
    // exit in flight, adapter unable to read, EVM rescue
    // ------------------------------------------------------------------

    /// @dev The delivery of an exit arrived as native HYPE on the adapter, which cannot read HyperCore, so it cannot
    ///      pay the vault. The stuck-exit matrix is asserted before the request (an open request makes every sweep
    ///      revert first). After the delay the owner rescues the native HYPE as WHYPE: the money is on the vault, the
    ///      record is eligible but still open and the stored value is still the lowered one.
    function testExitStuckWithoutReadsEvmRescueMovesTheNativeHypeToTheVaultAndTheStoredValueWaits() public {
        _stuckExitRescuedToVault();

        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the native HYPE reached the vault as WHYPE");
        assertEq(_adapterNativeWei(), 0, "no native HYPE left on the adapter");
        assertEq(_adapterWhypeWei(), 0, "no WHYPE left on the adapter");
        assertEq(_deliveredStored(), 0, "a rescue is not a delivery: the stored counter is zero");
        assertEq(_deliveredWei(), 0, "a rescue is not a delivery: the view is zero");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted),
            "the transfer itself stays open"
        );
        assertFalse(_rescueState().retired, "an EVM rescue does not retire the adapter");

        // eligible, open, stored value still the lowered (S - A) + W; the balances already say W + A
        _assertRecord(
            "after the EVM rescue",
            true,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );
        assertEq(_expectedReportedUsd6(), _value0, "the balances equal the value before the transfer");
        assertEq(_reportedUsd6(), _value0 - _hypeUsd6(ROUTE_CORE_WEI), "the stored value is lower by the transfer");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE only changed its place");
    }

    // ------------------------------------------------------------------
    // enter in flight, credit on the adapter's Core account
    // ------------------------------------------------------------------

    /// @dev Large amount (more than half of the Core value of the vault): the stored value is `S + A`, the live value
    ///      is `S`, so the refresh after the timeout reverts and the record stays open. The owner sends the credit
    ///      back to the vault's Core account (a rescue on HyperCore: the adapter is retired), the simulator executes
    ///      the action, and the refresh of the maintenance batch passes with an unchanged value.
    function testEnterStuckWithoutReadsCoreRescueReturnsTheCreditAndTheRefreshPassesWithAnUnchangedValue() public {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();
        assertEq(_value0, _coreUsd6(0, 1e8) + _evmUsd6(10e18), "start value from the balances");
        uint64 amount = 2e8;

        _enterBridge(2e18);
        assertEq(_stored55(), _hypeUsd6(1e8 + amount), "after execute(enter): S + A");
        assertEq(_stored7(), _evmUsd6(8e18), "after execute(enter): W - A");
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount, "the credit reached the adapter's account");
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit),
            "waiting to forward"
        );

        // the matrix of an adapter that cannot read, before any request
        uint64 startedAt = adapter.getTransfer().startedAt;
        _breakAdapterReads();
        vm.expectRevert(_precompileFailed());
        adapter.finalize();
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector,
                uint256(startedAt) + QUIET_PASS
            )
        );
        adapter.abandon();
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.sweepToVault();
        vm.expectRevert(_busy(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.sweepCoreToVault(MIN_SWEEP_WEI);
        _restoreAdapterReads();

        // timeout passed: eligible and open; the refresh trips the breaker, so nothing can latch the record
        _passTransferTimeout();
        _assertRecord("after the timeout", true, true, _hypeUsd6(1e8 + amount), _evmUsd6(8e18));
        vm.expectRevert(_navJumpError(_hypeUsd6(1e8 + amount), _hypeUsd6(1e8)));
        _refreshAndTotalAssets();
        _assertRecord("after the refused refresh", true, true, _hypeUsd6(1e8 + amount), _evmUsd6(8e18));

        // after the quiet delay the abandon still needs the read
        vm.warp(block.timestamp + QUIET_PASS);
        _breakAdapterReads();
        vm.expectRevert(_precompileFailed());
        adapter.abandon();
        _restoreAdapterReads();

        _closeVaultAndPrepareBatch();
        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();

        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted(HYPE_TOKEN, amount);
        _breakAdapterReads();
        _rescueCoreToVault(HYPE_TOKEN, amount);
        _restoreAdapterReads();
        assertTrue(_rescueState().retired, "the first rescue on HyperCore retires the adapter");
        assertFalse(adapter.isIdle(), "a retired adapter is never idle");
        assertEq(_hypeWei(), 1e8, "the action waits in the CoreWriter queue: nothing moved yet");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount, "the adapter's account is untouched until the block");

        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8 + amount, "the simulator executed the rescue: the credit is on the vault's account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the adapter is back to its reserve");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit),
            "the transfer stays open"
        );
        assertEq(_deliveredWei(), 0, "a rescue is not a delivery");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE came back to the vault");
        _assertRecord("after the Core rescue", true, true, _hypeUsd6(1e8 + amount), _evmUsd6(8e18));

        // the maintenance batch: the refresh is the same value, the record is latched
        _runBatchExpectingSettlement(false);
        _assertRecord("after the batch", false, true, _hypeUsd6(1e8 + amount), _evmUsd6(8e18));
        assertEq(_reportedUsd6(), _value0, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        _assertVaultClosed();

        // pinned: the transfer waits for funds that are no longer there (the adapter is retired anyway)
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "nothing to do");
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        adapter.finalize();
    }

    /// @dev Medium amount: the first refresh after the timeout (the vault was still open) stores the lower value `S`
    ///      and latches the record. The rescue returns the credit to the vault; the batch must raise the breaker for
    ///      the upward jump of `A`, refresh and restore the configuration, all in one transaction. The batch without
    ///      the raise reverts as a whole and the vault stays closed.
    function testEnterStuckWithTheLowerValueStoredCoreRescueNeedsTheBreakerRaisedInsideTheBatch() public {
        _seedWhype(10e18);
        _giveCoreHype(4e8);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();
        uint64 amount = 3e8;

        _enterBridge(3e18);
        assertEq(_stored55(), _hypeUsd6(4e8 + amount), "after execute(enter): S + A");
        CoreSimulatorLib.nextBlock();
        _passTransferTimeout();
        assertTrue(_pendingState().actionSettled, "eligible by the timeout");
        _refreshAndTotalAssets();
        _assertRecord("after the first refresh", false, true, _hypeUsd6(4e8), _evmUsd6(7e18));
        assertEq(
            _reportedUsd6(),
            _value0 - _hypeUsd6(amount),
            "the stored value is lower by the credit on the adapter"
        );

        _closeVaultAndPrepareBatch();
        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        _breakAdapterReads();
        _rescueCoreToVault(HYPE_TOKEN, amount);
        _restoreAdapterReads();
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 4e8 + amount, "the credit is on the vault's account");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE came back to the vault");
        assertEq(_reportedUsd6(), _value0 - _hypeUsd6(amount), "stored: still lower, no refresh while closed");

        // without the raise the jump up of A over S trips the breaker and the whole batch reverts
        bytes32 substratesHash = keccak256(
            abi.encode(PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID))
        );
        HyperCoreHypeBridgeRescueMaintenanceBatch.Step[] memory plain = _buildBatch(false);
        vm.expectRevert(_navJumpError(_hypeUsd6(4e8), _hypeUsd6(4e8 + amount)));
        _runSteps(plain);
        _assertVaultClosed();
        assertEq(_reportedUsd6(), _value0 - _hypeUsd6(amount), "nothing was stored");

        // with the raise: open, raise, refresh, restore, close
        _runBatch(true);
        _assertVaultClosed();
        _assertRecord("after the batch", false, true, _hypeUsd6(4e8 + amount), _evmUsd6(7e18));
        assertEq(_reportedUsd6(), _value0, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(
            keccak256(abi.encode(PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID))),
            substratesHash,
            "the configuration of market 55 is restored"
        );
    }

    // ------------------------------------------------------------------
    // the record is still open after the delay
    // ------------------------------------------------------------------

    /// @dev The timeout of the record is 30 days, longer than the rescue delay. Neither rescue closes the record: the
    ///      flows stand and the stored value stays until the timeout passes and a refresh latches the record; then
    ///      the value is the live one with the recovered amounts.
    function testRecordStillOpenAfterTheRescueDelayNoRescueClosesItAndTheValueIsLiveAfterTheTimeout() public {
        _grantExtraConfig(HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds, 30 days);
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();
        _startExitToDeliveredNative();
        uint256 storedAfterExit = _reportedUsd6();
        assertEq(storedAfterExit, _value0 - _hypeUsd6(ROUTE_CORE_WEI), "stored: lower by the transfer");

        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        assertFalse(_pendingState().actionSettled, "the record is not eligible: its timeout is 30 days");
        _assertRecord("after the delay", true, false, _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI), _evmUsd6(WHYPE_START));

        _rescueToVault(address(_whype));
        _assertRecord(
            "after the EVM rescue",
            true,
            false,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );
        assertEq(_deliveredWei(), 0, "the rescue is no delivery");
        _expectRefreshRefused();
        _expectDepositRefused();

        _rescueCoreToVault(HYPE_TOKEN, ADAPTER_RESERVE_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(
            _hypeWei(),
            HYPE_START - ROUTE_CORE_WEI + ADAPTER_RESERVE_WEI,
            "the reserve reached the vault's account"
        );
        _assertRecord(
            "after the Core rescue",
            true,
            false,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );
        _expectRefreshRefused();
        _expectDepositRefused();
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: only moved to the vault");

        // the timeout passes: eligible, still open until a refresh latches it, then the live value
        vm.warp(_pendingState().state.timeoutAt);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _assertRecord("at the timeout", true, true, _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI), _evmUsd6(WHYPE_START));
        _refreshAndTotalAssets();
        _assertRecord(
            "after the refresh",
            false,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI + ADAPTER_RESERVE_WEI),
            _evmUsd6(WHYPE_START + ROUTE_EVM_WEI)
        );
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances, with the recovered amounts");
        assertEq(
            _reportedUsd6(),
            _value0 + _hypeUsd6(ADAPTER_RESERVE_WEI),
            "the value before plus the recovered reserve"
        );
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: unchanged");
    }

    // ------------------------------------------------------------------
    // enter in flight, forward debit visible, adapter unable to read
    // ------------------------------------------------------------------

    /// @dev The forward of an enter was sent and its debit is visible on the adapter's account, but the adapter is
    ///      still in `ToCoreSubmitted` and the record is not latched. The effect read of the record goes through
    ///      `adapter.balanceOf`, so with the adapter's `0x801` read broken a refresh, a deposit and the pending
    ///      reader all revert until the transfer timeout. After the timeout the first refresh settles the record
    ///      from the timeout alone, without calling the adapter, and market 55 holds the live value with the
    ///      delivered HYPE.
    function testEnterForwardDebitVisibleWithAdapterReadBrokenTheRecordSettlesByTimeoutWithoutReadingTheAdapter()
        public
    {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();
        uint64 amount = 2e8;
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forwarded");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8 + amount, "the forward arrived on the vault's account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the debit is visible on the adapter's account");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted),
            "the adapter is still in the submitted phase"
        );
        assertEq(_deliveredStored(), 0, "the delivery is not stored yet");
        assertEq(_deliveredWei(), 2e18, "control: the view counts the visible debit while the reads work");
        _passWindow();
        assertTrue(_isPending(), "the record is not latched");
        assertTrue(
            _pendingState().actionSettled,
            "control: with the reads working the visible debit settles the record"
        );
        uint64 timeoutAt = _pendingState().state.timeoutAt;
        assertGt(timeoutAt, block.timestamp, "before the timeout");

        // before the timeout every path that reads the effect reverts on the adapter's balance read
        _breakAdapterReads();
        vm.expectRevert(_precompileFailed());
        _refreshAndTotalAssets();
        vm.expectRevert(_precompileFailed());
        _vault.read(address(_reader), abi.encodeCall(HyperCorePendingReader.pendingState, ()));
        _usdc.mint(_user, 1_000e6);
        vm.startPrank(_user);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(_precompileFailed());
        _vault.deposit(1_000e6, _user);
        vm.stopPrank();
        vm.expectRevert(_precompileFailed());
        _enterBridge(1e18);
        _restoreAdapterReads();
        assertTrue(_isPending(), "nothing latched the record");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the refused calls moved nothing");

        // after the timeout the first refresh settles the record without calling the adapter
        vm.warp(timeoutAt);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        vm.expectCall(address(adapter), abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.balanceOf.selector), 0);
        _breakAdapterReads();
        _refreshAndTotalAssets();
        _restoreAdapterReads();

        assertFalse(_isPending(), "the first refresh after the timeout latched the record");
        assertEq(_stored55(), _coreUsd6(0, 1e8 + amount), "market 55 holds the live value with the delivered HYPE");
        assertEq(_stored7(), _evmUsd6(8e18), "market 7 holds the remaining WHYPE");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_reportedUsd6(), _value0, "the value before the transfer, counted once");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE only changed its place");
    }

    // ------------------------------------------------------------------
    // exit before the credit arrived, Core rescue
    // ------------------------------------------------------------------

    /// @dev The HYPE of an exit sits on the adapter's Core account, the closing steps would still work, and the owner
    ///      returns the HYPE to the vault's Core account instead. After the timeout the value is `S + W`, nothing is
    ///      counted twice, and the batch raises the breaker for the jump of `A`.
    function testExitCreditOnTheAdapterCoreRescueReturnsTheHypeAndNothingIsCountedTwice() public {
        _creditAtAdapterThenCoreRescue();

        _runBatchExpectingSettlement(true);
        _assertVaultClosed();
        _assertRecord("after the batch", false, true, _coreUsd6(0, HYPE_START), _evmUsd6(WHYPE_START));
        assertEq(_reportedUsd6(), _value0, "the value before the transfer, counted once");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_vaultWhypeWei(), WHYPE_START, "no WHYPE was ever delivered");
        assertEq(_adapterNativeWei(), 0, "no native HYPE on the adapter");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: unchanged, no fee");
        assertEq(_deliveredWei(), 0, "a rescue is not a delivery");
    }

    // ------------------------------------------------------------------
    // the bridge closes with the request
    // ------------------------------------------------------------------

    /// @dev A transfer started before the request closes normally (the closing calls keep working and the record
    ///      settles through the delivery). While the request is open no new transfer starts and no sweep runs; the
    ///      guardian cancels, and without a rescue on HyperCore the next transfer passes.
    function testRequestClosesTheBridgeButTheOpenTransferClosesAndACancelWithoutCoreRescueReopensIt() public {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();

        _requestRescue();
        uint64 executableAt = _rescueState().executableAt;
        assertFalse(adapter.isIdle(), "an open request keeps the adapter from being free");

        // the transfer started before the request still closes
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forwards");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8 + 2e8, "the HYPE reached the vault's account");
        assertEq(_deliveredWei(), 2e18, "the view shows the delivery");
        _expectRefreshSettles();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.None), "the completion is recorded");
        assertEq(_deliveredStored(), 2e18, "the stored counter holds the delivery");
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "no transfer is open");
        assertFalse(adapter.isIdle(), "still not free: the request is open");

        // refused: the fuse before any funds move, the adapter directly, both sweeps
        uint256 vaultWhype = _vaultWhypeWei();
        bytes memory busy = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
            address(adapter)
        );
        vm.expectRevert(busy);
        _enterBridge(1e18);
        vm.expectRevert(busy);
        _exitBridge(1e8);
        assertEq(_vaultWhypeWei(), vaultWhype, "no WHYPE left the vault");
        assertFalse(_isPending(), "the refused transfers opened no record");
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "the adapter started nothing");
        vm.expectRevert(_requestOpen(executableAt));
        adapter.sweepToVault();
        vm.expectRevert(_requestOpen(executableAt));
        adapter.sweepCoreToVault(MIN_SWEEP_WEI);

        // the guardian cancels; no rescue on HyperCore happened, so the adapter works again
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueCancelled(_guardian, _owner);
        vm.prank(_guardian);
        adapter.cancelRescue();
        assertEq(_rescueState().requestedBy, address(0), "the request is gone");
        assertFalse(_rescueState().retired, "the adapter is not retired");
        assertTrue(adapter.isIdle(), "free again");

        _enterBridge(1e18);
        assertTrue(_isPending(), "the next transfer opened a record");
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit), "started");
        assertEq(adapter.getTransfer().amount, 1e8, "the amount of the next transfer");
    }

    // ------------------------------------------------------------------
    // the maintenance batch with the real access manager
    // ------------------------------------------------------------------

    /// @dev The runbook on a real factory access manager: the guardian closes the vault, direct governance and refresh
    ///      calls revert, the grants to the maintenance account work in the pause, one transaction reopens, refreshes
    ///      (the record is latched, `HyperCoreActionSettled`) and recloses; then the guardian opens the vault, the
    ///      owner releases the transit gate and the first deposit is priced with the recovered amount.
    function testMaintenanceBatchReopensRefreshesAndReclosesAndTheFirstDepositIsPricedWithTheRecoveredAmount() public {
        _stuckExitRescuedToVault();
        assertEq(
            _reportedUsd6(),
            _value0 - _hypeUsd6(ROUTE_CORE_WEI),
            "stored before the batch: lower by the transfer"
        );

        _runBatchExpectingSettlement(false);
        _assertVaultClosed();
        _assertRecord(
            "after the batch",
            false,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START + ROUTE_EVM_WEI)
        );
        assertEq(_reportedUsd6(), _value0, "stored: the value before the transfer, with the recovered amount");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: unchanged");

        // the guardian opens the vault for good; the transfer is still open at the adapter, so the transit gate
        // refuses the flows until the owner declares it taken over
        vm.prank(_guardian);
        _accessManager.updateTargetClosed(address(_vault), false);
        _expectUserDepositRefusedInTransit(1_000e6);
        _releaseTransit();

        // the first deposit is priced on the full value
        uint256 supply = _vault.totalSupply();
        uint256 nav = _usdc.balanceOf(address(_vault)) + _expectedReportedUsd6();
        assertEq(_vault.totalAssets(), nav, "NAV from the balances includes the recovered amount");
        uint256 shares = _userDeposit(1_000e6);
        assertEq(shares, _sharesFor(1_000e6, supply, nav), "shares priced on the full NAV");
        assertLt(
            shares,
            _sharesFor(1_000e6, supply, nav - _hypeUsd6(ROUTE_CORE_WEI)),
            "fewer shares than at the lowered value"
        );
        assertEq(_reportedUsd6(), _value0, "stored after the deposit");
    }

    /// @dev A failing step reverts the whole batch with the data of the failure: the vault stays closed, the record
    ///      stays open and nothing is stored. The same failing refresh reverts when called directly by the refresh
    ///      role holder, only because the vault is closed.
    function testMaintenanceBatchThatFailsMidwayLeavesTheVaultClosedAndTheRecordOpen() public {
        _creditAtAdapterThenCoreRescue();

        uint256 storedBefore = _reportedUsd6();
        HyperCoreHypeBridgeRescueMaintenanceBatch.Step[] memory plain = _buildBatch(false);
        vm.expectRevert(_navJumpError(_coreUsd6(0, HYPE_START - ROUTE_CORE_WEI), _coreUsd6(0, HYPE_START)));
        _runSteps(plain);
        _assertVaultClosed();
        _assertRecord(
            "after the failed batch",
            true,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );
        assertEq(_reportedUsd6(), storedBefore, "nothing was stored");
        (bool canRefresh, ) = _accessManager.canCall(
            address(_batch),
            address(_vault),
            PlasmaVault.updateMarketsBalances.selector
        );
        assertFalse(canRefresh, "closed: even the maintenance account cannot refresh outside the batch");
    }

    // ------------------------------------------------------------------
    // the rescue delay without a pause
    // ------------------------------------------------------------------

    /// @dev The rescue is announced a week ahead and the stored value is lowered by the amount that cannot be paid.
    ///      Also without a pause a deposit in the delay is refused by the transit gate, so nobody buys a part of the
    ///      amount to be recovered. The rescue alone does not open the gate; the requester's `releaseTransit()` does,
    ///      and a deposit after it is priced on the value with the recovered amount.
    function testDepositInTheRescueDelayIsRefusedAndAfterTheReleaseItGainsNothing() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        _value0 = _reportedUsd6();
        _startExitToDeliveredNative();
        _requestRescue();

        _passTransferTimeout();
        uint256 deposit = 1_000_000e6;
        assertEq(_expectedReportedUsd6(), _value0 - _hypeUsd6(ROUTE_CORE_WEI), "the balances exclude the native HYPE");
        _expectUserDepositRefusedInTransit(deposit);

        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        _rescueToVault(address(_whype));
        _refreshAndTotalAssets();
        assertEq(_reportedUsd6(), _value0, "the stored value is the value before the transfer again");
        _expectUserDepositRefusedInTransit(deposit);

        _releaseTransit();
        uint256 supply = _vault.totalSupply();
        uint256 navAfter = _usdc.balanceOf(address(_vault)) + _expectedReportedUsd6();
        assertEq(_vault.totalAssets(), navAfter, "NAV includes the recovered amount");
        uint256 shares = _userDeposit(deposit);
        assertEq(shares, _sharesFor(deposit, supply, navAfter), "priced on the value with the recovered amount");
        assertLe(_vault.convertToAssets(shares), deposit, "the depositor gained nothing");
    }

    // ------------------------------------------------------------------
    // retirement
    // ------------------------------------------------------------------

    /// @dev A rescue on HyperCore waits in the CoreWriter queue. The cancel does not recall it and does not reopen
    ///      the bridge: every start and sweep is refused for good, the fuses refuse as `AdapterBusy`. The held action
    ///      executes later and lands on the vault's account. A second rescue works, emits no second retirement.
    function testHeldCoreRescueRetiresTheAdapterAndACancelDoesNotReopenTheBridge() public {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        _ledger0 = _ledgerCoreWei();
        uint64 first = 5e7;

        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted(HYPE_TOKEN, first);
        _rescueCoreToVault(HYPE_TOKEN, first);
        _cancelRescue();

        // held: nothing moved, the request is gone, the adapter is retired
        assertEq(_hypeWei(), 1e8, "the vault's account is untouched: the action is held");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the adapter's account is untouched: the action is held");
        assertEq(_rescueState().requestedBy, address(0), "the request was cancelled");
        assertTrue(_rescueState().retired, "the retirement stays after the cancel");
        assertFalse(adapter.isIdle(), "not idle, now and for good");

        // refused everywhere
        bytes memory busy = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
            address(adapter)
        );
        vm.expectRevert(busy);
        _enterBridge(1e18);
        vm.expectRevert(busy);
        _exitBridge(1e8);
        assertFalse(_isPending(), "the refused transfers opened no record");
        assertEq(_vaultWhypeWei(), 5e18 * 2, "no WHYPE left the vault");
        bytes memory retired = abi.encodeWithSelector(
            IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterIsRetired.selector
        );
        vm.prank(address(_vault));
        vm.expectRevert(retired);
        adapter.startToCore(1e8);
        vm.prank(address(_vault));
        vm.expectRevert(retired);
        adapter.startToEvm(1e8);
        vm.expectRevert(retired);
        adapter.sweepToVault();
        vm.expectRevert(retired);
        adapter.sweepCoreToVault(MIN_SWEEP_WEI);
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.Idle));
        adapter.finalize();
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonNotAllowed.selector,
                IHyperCoreHypeBridgeAdapter.Phase.Idle
            )
        );
        adapter.abandon();

        // the held action executes and lands on the vault's account
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8 + first, "the held rescue reached the vault's account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI - first, "the adapter's account paid it");

        // a second rescue, with a new request: works, no second retirement
        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted(
            HYPE_TOKEN,
            ADAPTER_RESERVE_WEI - first
        );
        vm.getRecordedLogs();
        _rescueCoreToVault(HYPE_TOKEN, ADAPTER_RESERVE_WEI - first);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired.selector,
                "no second retirement event"
            );
        }
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8 + ADAPTER_RESERVE_WEI, "the whole reserve is on the vault's account");
        assertEq(_adapterCoreWei(), 0, "the adapter's account is empty");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: only moved to the vault");
    }

    /// @dev A transfer toward Core whose forward waits in the queue when the owner rescues on HyperCore: the adapter is
    ///      retired, both actions execute in order and reach only the vault's account, the later `finalize()` records
    ///      the completion without a delivery (the counter is unchanged) and the record of the vault closes through
    ///      the timeout, not through the counter.
    function testCoreRescueDuringAForwardSendsOnlyToTheVaultAndTheCounterStaysUnchangedAfterRetirement() public {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        _ledger0 = _ledgerCoreWei();
        uint64 amount = 2e8;
        uint64 rescued = 1e7;

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward queued");
        _requestRescue();
        _warpRescueDelay();
        _rescueCoreToVault(HYPE_TOKEN, rescued);
        assertEq(_deliveredWei(), 0, "after retirement the view infers nothing from a Core debit");

        _nextCoreBlockAfterTime();
        assertEq(_hypeWei(), 1e8 + amount + rescued, "both actions reached the vault's account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI - rescued, "the adapter's account paid both");
        assertEq(_adapterNativeWei(), 0, "no native HYPE on the adapter");
        assertEq(_adapterWhypeWei(), 0, "no WHYPE on the adapter");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: only moved to the vault");
        assertTrue(_pendingState().actionSettled, "the record is eligible by the timeout, not by the counter");
        assertTrue(_isPending(), "and still open");

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.None), "the completion is recorded");
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "the transfer is cleared");
        assertEq(_deliveredStored(), 0, "a retired adapter adds no delivery");
        assertEq(_deliveredWei(), 0, "the view stays zero");

        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the refresh latched the record");
        assertEq(_stored55(), _coreUsd6(0, 1e8 + amount + rescued), "market 55 is live");
        assertEq(_stored7(), _evmUsd6(8e18), "market 7 is W - A");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev USDC on the adapter's HyperCore account (left there by the daily dusting) is recovered by a rescue on
    ///      HyperCore with token index 0 and raises the value of market 55 by exactly its amount.
    function testCoreRescueOfUsdcFromTheAdapterAccountRaisesTheValueOfMarket55() public {
        _giveCoreHype(1e8);
        uint256 before55 = _stored55();
        assertEq(before55, _coreUsd6(0, 1e8), "market 55 holds the HYPE only");
        _ledger0 = _ledgerCoreWei();

        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        _rescueCoreToVault(USDC_TOKEN, ADAPTER_USDC_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(_usdcWei(), ADAPTER_USDC_WEI, "the USDC reached the vault's account");
        assertEq(HyperCoreLib.spotBalance(_adapter(), USDC_TOKEN).total, 0, "the adapter holds none");

        _refreshAndTotalAssets();
        assertEq(
            _stored55(),
            before55 + uint256(ADAPTER_USDC_WEI) / 100,
            "market 55 rose by the USDC, 8 to 6 decimals"
        );
        assertEq(_stored55(), _coreUsd6(ADAPTER_USDC_WEI, 1e8), "equals the balances");
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE is untouched");
    }

    // ------------------------------------------------------------------
    // scenario helpers
    // ------------------------------------------------------------------

    /// @dev Exit in flight, native HYPE on the adapter, the adapter cannot read. Runs the matrix before the request,
    ///      passes the timeout, closes the vault, requests the rescue, waits the delay and rescues the native HYPE as
    ///      WHYPE with the reads still broken for that call.
    function _stuckExitRescuedToVault() internal {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();
        assertEq(_value0, _expectedReportedUsd6(), "start value from the balances");
        assertEq(_value0, _coreUsd6(0, HYPE_START) + _evmUsd6(WHYPE_START), "start value computed independently");
        _startExitToDeliveredNative();

        _assertStuckExitMatrix();

        _passTransferTimeout();
        _assertRecord(
            "after the timeout",
            true,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );

        _closeVaultAndPrepareBatch();
        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();
        _assertRecord("after the delay", true, true, _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI), _evmUsd6(WHYPE_START));

        vm.expectEmit(false, false, false, true, _adapter());
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault(
            address(_whype),
            ROUTE_EVM_WEI,
            ROUTE_EVM_WEI
        );
        _breakAdapterReads();
        _rescueToVault(address(_whype));
        _restoreAdapterReads();
    }

    /// @dev Exit whose credit sits on the adapter's Core account, vault closed, rescue of the credit on HyperCore
    ///      executed by the simulator. The record is eligible and open, the stored value is still `S - A` and `W`.
    function _creditAtAdapterThenCoreRescue() internal {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        _value0 = _reportedUsd6();
        _ledger0 = _ledgerCoreWei();

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit),
            "the credit arrived, the bridge-out is not sent"
        );
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + ROUTE_CORE_WEI, "the HYPE is on the adapter's account");
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "closing would work");

        _passTransferTimeout();
        _assertRecord(
            "after the timeout",
            true,
            true,
            _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI),
            _evmUsd6(WHYPE_START)
        );
        _closeVaultAndPrepareBatch();
        _requestRescue();
        _warpRescueDelay();
        _nextCoreBlockAfterTime();

        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted(HYPE_TOKEN, ROUTE_CORE_WEI);
        _rescueCoreToVault(HYPE_TOKEN, ROUTE_CORE_WEI);
        assertEq(_hypeWei(), HYPE_START - ROUTE_CORE_WEI, "held in the queue: nothing moved yet");

        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), HYPE_START, "the HYPE is back on the vault's account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the adapter is back to its reserve");
        assertTrue(_rescueState().retired, "retired");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit),
            "the transfer stays open"
        );
        assertEq(_ledgerCoreWei(), _ledger0, "ledger: the HYPE came back to the vault");
        _assertRecord("after the rescue", true, true, _coreUsd6(0, HYPE_START - ROUTE_CORE_WEI), _evmUsd6(WHYPE_START));
        assertEq(_expectedReportedUsd6(), _value0, "the balances equal the value before the transfer");
    }

    /// @dev Exit, Core block, bridge-out, Core block: the delivery is native HYPE on the adapter, WHYPE not paid.
    function _startExitToDeliveredNative() internal {
        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterNativeWei(), ROUTE_EVM_WEI, "the delivery is native HYPE on the adapter");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted),
            "the adapter would pay the vault"
        );
    }

    /// @dev Every function that reads HyperCore reverts on the read of the adapter's balance; the recovery matrix of a
    ///      delivered exit. Asserted before the request: an open request makes the sweeps revert first.
    function _assertStuckExitMatrix() internal {
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        bytes memory submitted = _busy(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted);
        _breakAdapterReads();
        vm.expectRevert(_precompileFailed());
        adapter.finalize();
        // the delivery is on the adapter: refused before any HyperCore read
        vm.expectPartialRevert(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonDeliveryArrived.selector);
        adapter.abandon();
        vm.expectRevert(submitted);
        adapter.sweepToVault();
        vm.expectRevert(submitted);
        adapter.sweepCoreToVault(MIN_SWEEP_WEI);
        vm.expectRevert(_precompileFailed());
        adapter.nextStep();
        _restoreAdapterReads();
        // with the reads back the adapter pays at once: the exit would have closed
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "control: reads work");
    }

    // ------------------------------------------------------------------
    // vault closing and the maintenance batch
    // ------------------------------------------------------------------

    /// @dev The guardian closes the vault; direct governance and refresh calls revert; the owner and the atomist grant
    ///      the maintenance account its roles in the pause (the grants are calls to the access manager, not to the
    ///      closed vault).
    function _closeVaultAndPrepareBatch() internal {
        vm.prank(_guardian);
        _accessManager.updateTargetClosed(address(_vault), true);
        _assertVaultClosed();

        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = MARKET_ID;
        vm.prank(_atomist);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _atomist));
        _vault.updateMarketsBalances(marketIds);
        address[] memory fuses = new address[](1);
        fuses[0] = address(0x1234);
        vm.prank(_fuseManager);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _fuseManager));
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);
        vm.prank(_fuseManager);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _fuseManager));
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, new bytes32[](0));

        vm.startPrank(_owner);
        _accessManager.grantRole(Roles.GUARDIAN_ROLE, address(_batch), 0);
        vm.stopPrank();
        vm.startPrank(_atomist);
        _accessManager.grantRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, address(_batch), 0);
        _accessManager.grantRole(Roles.FUSE_MANAGER_ROLE, address(_batch), 0);
        vm.stopPrank();
        (bool isGuardian, uint32 delay) = _accessManager.hasRole(Roles.GUARDIAN_ROLE, address(_batch));
        assertTrue(isGuardian, "the maintenance account is a guardian");
        assertEq(delay, 0, "with a zero execution delay");
    }

    function _assertVaultClosed() internal view {
        (bool atomistCanRefresh, ) = _accessManager.canCall(
            _atomist,
            address(_vault),
            PlasmaVault.updateMarketsBalances.selector
        );
        assertFalse(atomistCanRefresh, "the vault is closed: nobody can refresh it");
        (bool operatorCanExecute, ) = _accessManager.canCall(
            address(this),
            address(_vault),
            PlasmaVault.execute.selector
        );
        assertFalse(operatorCanExecute, "the vault is closed: nobody can execute");
    }

    /// @dev Runs the batch and expects the settlement event of the open record with its nonce.
    function _runBatchExpectingSettlement(bool raiseBreaker_) internal {
        uint256 nonce = uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + NONCE_SLOT_OFFSET)));
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCorePendingLib.HyperCoreActionSettled(nonce);
        _runBatch(raiseBreaker_);
    }

    /// @dev One transaction of the maintenance account: open the vault; optionally raise `MaxNavJumpBps` (fuse
    ///      manager); refresh market 55 (markets 55 and 7 through the dependency); restore the configuration; close.
    function _runBatch(bool raiseBreaker_) internal {
        _runSteps(_buildBatch(raiseBreaker_));
    }

    function _runSteps(HyperCoreHypeBridgeRescueMaintenanceBatch.Step[] memory steps_) internal {
        vm.prank(_owner);
        _batch.run(steps_);
    }

    function _buildBatch(
        bool raiseBreaker_
    ) internal view returns (HyperCoreHypeBridgeRescueMaintenanceBatch.Step[] memory steps) {
        bytes32[] memory original = PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID);
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = MARKET_ID;
        steps = new HyperCoreHypeBridgeRescueMaintenanceBatch.Step[](raiseBreaker_ ? 5 : 3);
        uint256 index;
        steps[index++] = HyperCoreHypeBridgeRescueMaintenanceBatch.Step(
            address(_accessManager),
            abi.encodeCall(IporFusionAccessManager.updateTargetClosed, (address(_vault), false))
        );
        if (raiseBreaker_) {
            steps[index++] = HyperCoreHypeBridgeRescueMaintenanceBatch.Step(
                address(_vault),
                abi.encodeWithSelector(
                    PlasmaVaultGovernance.grantMarketSubstrates.selector,
                    MARKET_ID,
                    _withNavJumpBps(original, RAISED_NAV_JUMP_BPS)
                )
            );
        }
        steps[index++] = HyperCoreHypeBridgeRescueMaintenanceBatch.Step(
            address(_vault),
            abi.encodeCall(PlasmaVault.updateMarketsBalances, (marketIds))
        );
        if (raiseBreaker_) {
            steps[index++] = HyperCoreHypeBridgeRescueMaintenanceBatch.Step(
                address(_vault),
                abi.encodeWithSelector(PlasmaVaultGovernance.grantMarketSubstrates.selector, MARKET_ID, original)
            );
        }
        steps[index++] = HyperCoreHypeBridgeRescueMaintenanceBatch.Step(
            address(_accessManager),
            abi.encodeCall(IporFusionAccessManager.updateTargetClosed, (address(_vault), true))
        );
    }

    function _withNavJumpBps(
        bytes32[] memory original_,
        uint256 bps_
    ) internal pure returns (bytes32[] memory extended) {
        extended = new bytes32[](original_.length + 1);
        for (uint256 i; i < original_.length; ++i) {
            extended[i] = original_[i];
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        extended[original_.length] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps,
            uint240(bps_)
        );
    }

    // ------------------------------------------------------------------
    // reads and expectations
    // ------------------------------------------------------------------

    /// @dev The three things kept apart: the record is open (not latched) or latched, it is eligible by the
    ///      timeout (only meaningful while open) and the stored values of the two markets.
    function _assertRecord(
        string memory label_,
        bool open_,
        bool eligible_,
        uint256 stored55_,
        uint256 stored7_
    ) internal view {
        assertEq(_isPending(), open_, string.concat(label_, ": record open (not latched)"));
        if (open_) {
            assertEq(_pendingState().actionSettled, eligible_, string.concat(label_, ": record eligible by timeout"));
        }
        assertEq(_stored55(), stored55_, string.concat(label_, ": stored market 55"));
        assertEq(_stored7(), stored7_, string.concat(label_, ": stored market 7"));
    }

    function _pendingState() internal view returns (HyperCorePendingReader.PendingStateResult memory) {
        return
            abi.decode(
                _vault.read(address(_reader), abi.encodeCall(HyperCorePendingReader.pendingState, ())).data,
                (HyperCorePendingReader.PendingStateResult)
            );
    }

    /// @dev The HyperCore balance read reverts for the adapter's account; the vault's reads keep working.
    function _breakAdapterReads() internal {
        vm.mockCallRevert(SPOT_BALANCE_PRECOMPILE, abi.encode(_adapter()), bytes(""));
    }

    function _restoreAdapterReads() internal {
        vm.clearMockedCalls();
    }

    /// @dev Time passes the timeout of the record, with a Core block and a new EVM block.
    function _passTransferTimeout() internal {
        vm.warp(block.timestamp + TIMEOUT_PASS);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
    }

    /// @dev After a time-only jump: a new EVM block and a Core block, so the L1 block gate of the record passes.
    function _nextCoreBlockAfterTime() internal {
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
    }

    function _expectDepositRefused() internal {
        _usdc.mint(_user, 1_000e6);
        vm.startPrank(_user);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()));
        _vault.deposit(1_000e6, _user);
        vm.stopPrank();
    }

    /// @dev Adds one `Config` substrate to the current list of market 55 (`grantMarketSubstrates` replaces the list).
    function _grantExtraConfig(HyperCoreSubstrateLib.ConfigKey key_, uint240 value_) internal {
        bytes32[] memory current = PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID);
        bytes32[] memory extended = new bytes32[](current.length + 1);
        for (uint256 i; i < current.length; ++i) {
            extended[i] = current[i];
        }
        extended[current.length] = HyperCoreSubstrateLib.encodeConfig(key_, value_);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, extended);
    }

    function _navJumpError(uint256 storedUsd6_, uint256 liveUsd6_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreValuationLib.HyperCoreNavJumpExceeded.selector,
                storedUsd6_ * 1e12,
                liveUsd6_ * 1e12,
                DEFAULT_NAV_JUMP_BPS
            );
    }

    function _precompileFailed() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, SPOT_BALANCE_PRECOMPILE);
    }

    function _busy(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterBusy.selector, phase_);
    }

    function _nothingToDo(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector, phase_);
    }

    function _requestOpen(uint64 executableAt_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequestOpen.selector,
                executableAt_
            );
    }

    /// @dev ERC-4626 conversion with the vault's decimals offset, floor rounding.
    function _sharesFor(uint256 assets_, uint256 supply_, uint256 nav_) internal view returns (uint256) {
        uint256 offset = uint256(_vault.decimals()) - uint256(_usdc.decimals());
        return (assets_ * (supply_ + 10 ** offset)) / (nav_ + 1);
    }

    function _assetsFor(uint256 shares_, uint256 supply_, uint256 nav_) internal view returns (uint256) {
        uint256 offset = uint256(_vault.decimals()) - uint256(_usdc.decimals());
        return (shares_ * (nav_ + 1)) / (supply_ + 10 ** offset);
    }
}
