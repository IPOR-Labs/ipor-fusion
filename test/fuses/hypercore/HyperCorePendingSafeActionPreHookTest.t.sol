// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {ExecuteData} from "../../../contracts/managers/context/ContextManager.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";

/// @dev Runs the hook by delegatecall, the way `PreHooksHandler` does, and bubbles the revert data up. The pending
///      record lives in the storage of this contract (the hook and the library read it under delegatecall), so a test
///      can hold a real record here without wiring the hook on a flow selector of a real vault.
contract PendingSafeHookDelegateHarness {
    function enqueueBridgeRecord(
        address asset_,
        uint256 expectedBalance_,
        uint64 windowSeconds_,
        uint64 timeoutSeconds_
    ) external {
        HyperCorePendingLib.enqueueTransferWithEffect(
            0,
            windowSeconds_,
            1,
            bytes32(0),
            HyperCorePendingLib.EFFECT_EVM_BALANCE,
            0,
            asset_,
            expectedBalance_,
            timeoutSeconds_
        );
    }

    function enqueueCoreSpotRecord(uint64 windowSeconds_) external {
        HyperCorePendingLib.enqueueTransferWithEffect(
            0,
            windowSeconds_,
            1,
            bytes32(0),
            HyperCorePendingLib.EFFECT_CORE_SPOT,
            0,
            address(0),
            type(uint256).max,
            1 days
        );
    }

    function recordPending() external view returns (bool) {
        return HyperCorePendingLib.get().actionClass != 0;
    }

    function recordLive() external view returns (bool) {
        return HyperCorePendingLib.isActionPending();
    }

    function recordPendingUntil() external view returns (uint64) {
        return HyperCorePendingLib.get().pendingUntil;
    }

    function recordTimeoutAt() external view returns (uint64) {
        return HyperCorePendingLib.get().timeoutAt;
    }

    function runHook(address hook_, bytes4 selector_) external {
        (bool ok, bytes memory ret) = hook_.delegatecall(
            abi.encodeCall(HyperCorePendingSafeActionPreHook.run, (selector_))
        );
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// @notice IL-9778: matrix of caller x selector x pending state for `HyperCorePendingSafeActionPreHook`, run through
///         the real vault path (FusionFactory vault + offline Core simulator). The "entry contract" is a deployed
///         `HyperCorePendingSafeExecutor` with ALPHA_ROLE used through `vm.prank`: the hook only knows its address. The test contract itself holds ALPHA_ROLE
///         and plays "Alpha".
contract HyperCorePendingSafeActionPreHookTest is HyperCoreEffectSettlementBase {
    address internal _entry;
    address internal _stranger = makeAddr("STRANGER");
    HyperCorePendingSafeActionPreHook internal _hook;
    HyperCorePendingReader internal _pendingReader;

    function setUp() public override {
        super.setUp();
        _entry = address(new HyperCorePendingSafeExecutor());
        _hook = new HyperCorePendingSafeActionPreHook(_entry);
        _pendingReader = new HyperCorePendingReader();

        vm.startPrank(_atomist);
        _accessManager.grantRole(Roles.ALPHA_ROLE, _entry, 0);
        _accessManager.grantRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, _entry, 0);
        _accessManager.grantRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, address(this), 0);
        vm.stopPrank();

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(_hook);
        implementations[1] = address(_hook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    // ------------------------------------------------------------------
    // wiring, constructor, getter
    // ------------------------------------------------------------------
    function testHookIsWiredOnExecuteAndUpdateMarketsBalances() public view {
        assertEq(
            PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.execute.selector),
            address(_hook)
        );
        assertEq(
            PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.updateMarketsBalances.selector),
            address(_hook)
        );
    }

    function testPendingSafeExecutorGetterReturnsConstructorAddress() public view {
        assertEq(_hook.PENDING_SAFE_EXECUTOR(), _entry);
    }

    function testConstructorRejectsZeroAddress() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeActionPreHook.HyperCorePendingSafeActionPreHookZeroExecutor.selector
            )
        );
        new HyperCorePendingSafeActionPreHook(address(0));
    }

    function testConstructorRejectsExecutorWithoutCode() public {
        address eoa = makeAddr("EOA_WITHOUT_CODE");
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeActionPreHook.HyperCorePendingSafeActionPreHookExecutorWithoutCode.selector,
                eoa
            )
        );
        new HyperCorePendingSafeActionPreHook(eoa);
    }

    // ------------------------------------------------------------------
    // six share-priced selectors, hook run by delegatecall (no record, then pending)
    // ------------------------------------------------------------------
    function testWrongSelectorRevertsForEveryShareFlowWhenNothingPending() public {
        PendingSafeHookDelegateHarness harness = new PendingSafeHookDelegateHarness();
        bytes4[6] memory flows = _flowSelectors();
        for (uint256 i; i < flows.length; ++i) {
            vm.expectRevert(_wrongSelector(flows[i]));
            harness.runHook(address(_hook), flows[i]);
        }
    }

    /// @dev C-010 b: the record must exist in the storage the hook reads (the harness, under delegatecall). A record in
    ///      the vault would leave the harness empty and the test would pass without a pending record.
    function testWrongSelectorRevertsForEveryShareFlowWhilePending() public {
        PendingSafeHookDelegateHarness harness = new PendingSafeHookDelegateHarness();
        harness.enqueueCoreSpotRecord(1 hours);
        assertTrue(harness.recordLive(), "record in transit in the hook context");
        assertGt(harness.recordPendingUntil(), block.timestamp, "inside the window");
        bytes4[6] memory flows = _flowSelectors();
        for (uint256 i; i < flows.length; ++i) {
            // the entry contract gets no exception under a flow selector either
            vm.prank(_entry);
            vm.expectRevert(_wrongSelector(flows[i]));
            harness.runHook(address(_hook), flows[i]);
        }
        assertTrue(harness.recordLive(), "record untouched by the reverted runs");
    }

    // ------------------------------------------------------------------
    // state: no record
    // ------------------------------------------------------------------
    function testNoRecordExecutePassesForAlphaAndEntry() public {
        assertFalse(_isPending());
        _vault.execute(new FuseAction[](0));
        vm.prank(_entry);
        _vault.execute(new FuseAction[](0));
    }

    function testNoRecordUpdateMarketsBalancesPassesForAlphaAndEntry() public {
        uint256[] memory marketIds = _marketIdsOf(MARKET_ID);
        _vault.updateMarketsBalances(marketIds);
        vm.prank(_entry);
        _vault.updateMarketsBalances(marketIds);
    }

    // ------------------------------------------------------------------
    // state: window (pending)
    // ------------------------------------------------------------------
    /// @dev The entry contract passing while the record is pending is the only path through the executor branch. The
    ///      mutation M4 (branch made unconditional, the exception widened to every caller) turns
    ///      `testWindowExecuteFromAlphaRevertsPending` red, not this test (`scripts/mutation/report.md`).
    function testWindowExecuteFromEntryPasses() public {
        _enqueueWindowRecord();
        assertTrue(_isPendingLive(), "window open");
        vm.recordLogs();
        vm.prank(_entry);
        _vault.execute(new FuseAction[](0));
        assertEq(_countSettled(vm.getRecordedLogs()), 0, "nothing settled inside the window");
        assertTrue(_isPendingLive(), "record untouched by the entry call");
    }

    function testWindowExecuteFromAlphaRevertsPending() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(new FuseAction[](0));
    }

    function testWindowUpdateMarketsBalancesFromAlphaRevertsPending() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
    }

    function testWindowUpdateMarketsBalancesFromEntryRevertsPending() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        vm.prank(_entry);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
    }

    function testWindowStrangerExecuteFailsAccessControlBeforeHook() public {
        _enqueueWindowRecord();
        vm.prank(_stranger);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _stranger));
        _vault.execute(new FuseAction[](0));
    }

    function testWindowStrangerUpdateMarketsBalancesFailsAccessControlBeforeHook() public {
        _enqueueWindowRecord();
        vm.prank(_stranger);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _stranger));
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
    }

    // ------------------------------------------------------------------
    // state: record settled by time, not yet cleared
    // ------------------------------------------------------------------
    function testSettledRecordIsLatchedOnceAndExecutePassesForAlpha() public {
        _enqueueWindowRecord();
        uint256 nonce = _pendingNonce();
        _timeSettle();
        assertTrue(_isPending(), "settled record still stored");

        vm.recordLogs();
        _vault.execute(new FuseAction[](0));
        assertEq(_countSettledWithNonce(vm.getRecordedLogs(), nonce), 1, "one HyperCoreActionSettled(nonce)");
        assertFalse(_isPending(), "record cleared");
    }

    function testSettledRecordIsLatchedAndExecutePassesForEntry() public {
        _enqueueWindowRecord();
        uint256 nonce = _pendingNonce();
        _timeSettle();

        vm.recordLogs();
        vm.prank(_entry);
        _vault.execute(new FuseAction[](0));
        assertEq(_countSettledWithNonce(vm.getRecordedLogs(), nonce), 1, "one HyperCoreActionSettled(nonce)");
        assertFalse(_isPending(), "record cleared");
    }

    function testSettledRecordUpdateMarketsBalancesPassesForAlphaAndEntryAndLatches() public {
        _enqueueWindowRecord();
        uint256 nonce = _pendingNonce();
        _timeSettle();

        vm.recordLogs();
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
        assertEq(_countSettledWithNonce(vm.getRecordedLogs(), nonce), 1, "alpha: one settled event");
        assertFalse(_isPending(), "record cleared");

        // a second call emits nothing more
        vm.recordLogs();
        vm.prank(_entry);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
        assertEq(_countSettled(vm.getRecordedLogs()), 0, "entry: nothing left to settle");
    }

    function testSettledRecordUpdateMarketsBalancesFromEntryLatches() public {
        _enqueueWindowRecord();
        uint256 nonce = _pendingNonce();
        _timeSettle();

        vm.recordLogs();
        vm.prank(_entry);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));
        assertEq(_countSettledWithNonce(vm.getRecordedLogs(), nonce), 1, "one settled event");
        assertFalse(_isPending(), "record cleared");
    }

    function testSettledRecordStrangerFailsAccessControlAndRecordStaysUncleared() public {
        _enqueueWindowRecord();
        _timeSettle();
        vm.prank(_stranger);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", _stranger));
        _vault.execute(new FuseAction[](0));
        assertTrue(_isPending(), "the hook did not run for the stranger");
    }

    // ------------------------------------------------------------------
    // C-010 a: the hook reads the raw caller of the vault, not the ContextManager context sender
    // ------------------------------------------------------------------
    /// @dev Synthetic relay: the entry contract is the context sender (it holds ALPHA_ROLE, so access control passes),
    ///      the direct caller of the vault is the ContextManager. The hook must treat it as any other caller. A hook
    ///      that read the context sender would let this batch through (mutation M8).
    function testWindowExecuteRelayedByContextManagerWithEntryAsContextSenderRevertsPending() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        ExecuteData memory relay = _relayExecute();
        vm.prank(_entry);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _contextManager.runWithContext(relay);
        assertTrue(_isPendingLive(), "record untouched");
    }

    /// @dev Documents the behaviour: a relayed call has the ContextManager as direct caller and gets no exception, also
    ///      with Alpha as the context sender.
    function testWindowExecuteRelayedByContextManagerFromAlphaRevertsPending() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        ExecuteData memory relay = _relayExecute();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _contextManager.runWithContext(relay);
    }

    /// @dev Control: outside the window the relay itself works for both context senders, so the two reverts above come
    ///      from the hook and not from the relay setup.
    function testNoRecordExecuteRelayedByContextManagerPasses() public {
        assertFalse(_isPending());
        ExecuteData memory relay = _relayExecute();
        _contextManager.runWithContext(relay);
        vm.prank(_entry);
        _contextManager.runWithContext(relay);
        assertFalse(_isPending());
    }

    // ------------------------------------------------------------------
    // C-010 c: failed settlement reads revert `execute` for the entry contract too (fail-closed)
    // ------------------------------------------------------------------
    function testWindowExecuteFromEntryRevertsWhenL1BlockReadFails() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        uint256 nonce = _pendingNonce();
        // the time gate is open, so the hook reads the L1 block precompile; the empty batch reads nothing itself
        vm.warp(pendingUntil);
        address precompile = address(uint160(0x809));
        bytes memory precompileCode = precompile.code;
        assertGt(precompileCode.length, 0, "simulator provides 0x809");
        vm.etch(precompile, "");

        bytes memory failed = abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, precompile);
        vm.prank(_entry);
        vm.expectRevert(failed);
        _vault.execute(new FuseAction[](0));
        vm.expectRevert(failed);
        _vault.execute(new FuseAction[](0));

        // code back and a later L1 block: the entry call passes and latches the record
        vm.etch(precompile, precompileCode);
        CoreSimulatorLib.nextBlock();
        vm.recordLogs();
        vm.prank(_entry);
        _vault.execute(new FuseAction[](0));
        assertEq(_countSettledWithNonce(vm.getRecordedLogs(), nonce), 1, "one HyperCoreActionSettled(nonce)");
        assertFalse(_isPending(), "record cleared");
    }

    function testBridgeRecordFromEntryRevertsWhileEffectTokenReadRevertsAndPassesAtTimeout() public {
        PendingSafeHookDelegateHarness harness = new PendingSafeHookDelegateHarness();
        harness.enqueueBridgeRecord(address(_usdc), 1_000e6, 10, 100);
        uint64 pendingUntil = harness.recordPendingUntil();
        uint64 timeoutAt = harness.recordTimeoutAt();
        assertEq(timeoutAt, pendingUntil + 100, "timeout after the window");
        // time and L1 block gates are satisfied from `pendingUntil` on
        CoreSimulatorLib.nextBlock();
        bytes memory tokenRevert = abi.encodeWithSignature("EffectTokenReadFailed()");
        vm.mockCallRevert(address(_usdc), abi.encodeCall(IERC20.balanceOf, (address(harness))), tokenRevert);

        bytes4 executeSelector = PlasmaVault.execute.selector;
        vm.warp(pendingUntil);
        vm.prank(_entry);
        vm.expectRevert(tokenRevert);
        harness.runHook(address(_hook), executeSelector);
        assertTrue(harness.recordPending(), "record kept");

        vm.warp(timeoutAt - 1);
        vm.prank(_entry);
        vm.expectRevert(tokenRevert);
        harness.runHook(address(_hook), executeSelector);
        assertTrue(harness.recordPending(), "record kept");

        // at `timeoutAt` the effect is no longer read: the call passes with the mock still active and latches
        vm.warp(timeoutAt);
        vm.prank(_entry);
        harness.runHook(address(_hook), executeSelector);
        assertFalse(harness.recordPending(), "record cleared at the timeout");
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------
    /// @dev Deposits to Core, lets it settle, then enqueues a margin move (TIMING settlement) and returns its
    ///      `pendingUntil`. The record is inside its window right after the call.
    function _enqueueWindowRecord() internal returns (uint64 pendingUntil) {
        FuseAction[] memory deposit = new FuseAction[](1);
        deposit[0] = FuseAction(
            address(_depositFuse),
            abi.encodeWithSelector(
                HyperCoreDepositFuse.enter.selector,
                HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: 100_000e6})
            )
        );
        // the hook is wired on execute: settle the deposit through the entry contract path once the window is over
        _vault.execute(deposit);
        _settle(2);
        // clear the settled deposit record through a first call, then enqueue the margin move
        _vault.execute(new FuseAction[](0));

        FuseAction[] memory margin = new FuseAction[](1);
        margin[0] = FuseAction(
            address(_marginFuse),
            abi.encodeWithSelector(
                HyperCoreMarginFuse.enter.selector,
                HyperCoreMarginFuseEnterData({usd6: 10_000e6, toPerp: true})
            )
        );
        _vault.execute(margin);
        pendingUntil = uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
        assertTrue(pendingUntil > block.timestamp, "inside the window");
    }

    function _relayExecute() internal view returns (ExecuteData memory relay) {
        relay.targets = new address[](1);
        relay.targets[0] = address(_vault);
        relay.datas = new bytes[](1);
        relay.datas[0] = abi.encodeCall(_vault.execute, (new FuseAction[](0)));
    }

    function _timeSettle() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
    }

    function _pendingNonce() internal view returns (uint256) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.pendingState, ())
        );
        return abi.decode(r.data, (HyperCorePendingReader.PendingStateResult)).state.actionNonce;
    }

    function _isPendingLive() internal view returns (bool) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.isActionPending, ())
        );
        return abi.decode(r.data, (bool));
    }

    function _countSettled(Vm.Log[] memory logs_) internal view returns (uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_vault) &&
                logs_[i].topics[0] == HyperCorePendingLib.HyperCoreActionSettled.selector
            ) ++count;
        }
    }

    function _countSettledWithNonce(Vm.Log[] memory logs_, uint256 nonce_) internal view returns (uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_vault) &&
                logs_[i].topics[0] == HyperCorePendingLib.HyperCoreActionSettled.selector &&
                abi.decode(logs_[i].data, (uint256)) == nonce_
            ) ++count;
        }
    }

    function _flowSelectors() private pure returns (bytes4[6] memory flows) {
        flows[0] = PlasmaVault.deposit.selector;
        flows[1] = PlasmaVault.depositWithPermit.selector;
        flows[2] = PlasmaVault.mint.selector;
        flows[3] = PlasmaVault.withdraw.selector;
        flows[4] = PlasmaVault.redeem.selector;
        flows[5] = PlasmaVault.redeemFromRequest.selector;
    }

    function _wrongSelector(bytes4 selector_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(HyperCorePendingSafeActionPreHook.HyperCorePreHookWrongSelector.selector, selector_);
    }
}
