// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IPreHook} from "../IPreHook.sol";
import {PlasmaVault} from "../../../vaults/PlasmaVault.sol";
import {HyperCorePendingLib} from "../../../fuses/hypercore/lib/HyperCorePendingLib.sol";

/// @title HyperCorePendingSafeActionPreHook
/// @notice Variant of `HyperCorePendingActionPreHook` (IL-9778): while a HyperCore transfer is pending it still blocks
///         ordinary `execute` and external `updateMarketsBalances` calls, but lets `execute` through when the direct
///         caller of the vault is the entry contract `PENDING_SAFE_EXECUTOR` (`HyperCorePendingSafeExecutor`). That
///         contract forwards only batches in which every action is marked pending-safe by its fuse (reduce-only
///         orders, cancels, Hyperlend repay and supply), so ALPHA can reduce risk while a transfer is in flight.
/// @dev The hook receives only the selector (`PreHooksHandler._runPreHook`), so it cannot inspect the batch; the entry
///      contract does that. The trust of this hook lies entirely in the code at `PENDING_SAFE_EXECUTOR` and in the
///      fuses that answer the pending-safe marker (`IHyperCorePendingSafeFuse.isHyperCorePendingSafe`).
///
///      Order of the steps in `run` (the body of `HyperCorePendingActionPreHook.run` plus one branch):
///      1. Under the six share-priced flows (deposit, depositWithPermit, mint, withdraw, redeem, redeemFromRequest)
///         revert `HyperCorePreHookWrongSelector`, even when nothing is pending (IL-8529).
///      2. Latch a settled record: `HyperCorePendingLib.settleIfReady()` clears it and emits `HyperCoreActionSettled`.
///      3. Nothing pending: return.
///      4. Pending, the selector is `execute` and the direct caller is `PENDING_SAFE_EXECUTOR`: return.
///      5. Otherwise revert `HyperCoreActionPending` (`HyperCorePendingLib.requireNotPendingAction()`).
///
///      Why settlement is latched before the caller check: an allowed action can lower the vault balance of the token
///      a Core -> EVM bridge record waits for (for example a plain Hyperlend repay in USDC). If the credit had already
///      landed but the record were not cleared, that action would push the balance below the snapshotted threshold,
///      `isEffectObserved()` would turn false again and the window would re-open until `timeoutAt`. Latching first
///      clears a settled record before any action runs, so nothing in the batch can re-open it. The exception does not
///      skip the settlement reads either: a failed L1-block read (0x809) or, before `timeoutAt`, a reverting effect
///      token read still reverts for every caller, the entry contract included (fail-closed, as in the old hook).
///
///      Caller: the hook runs by delegatecall in the vault context (`PreHooksHandler.sol`), so `msg.sender` is the
///      direct caller of the vault. The hook deliberately reads the raw `msg.sender`, not the vault's context sender
///      (`_msgSender()`): a call relayed by the ContextManager has the ContextManager as direct caller and gets no
///      exception. The vault checks access before it runs the hook (`_checkCanCall`), so the entry contract also needs
///      ALPHA_ROLE on the vault; without it the call reverts `AccessManagedUnauthorized` before the hook runs.
///      `PENDING_SAFE_EXECUTOR` is an immutable, read from the hook code also under delegatecall.
///
///      `updateMarketsBalances` stays blocked for every caller while a transfer is pending, the entry contract
///      included, exactly as in the old hook. The refresh that `execute` runs after its fuse loop is internal and does
///      not pass through this hook.
///
///      Wiring: register on `execute` and `updateMarketsBalances` in place of `HyperCorePendingActionPreHook`; the
///      share-priced flows keep a HyperCore capital-flow hook. Under the six flow selectors this hook reverts
///      `HyperCorePreHookWrongSelector`. On any other restricted vault function it behaves like the old hook (settle,
///      then revert while pending for every caller): the exception applies to `execute` only. The hook has no marker:
///      the governance wiring gate (`HyperCoreHookWiringLib.requireCapitalFlowWired`) checks only the six flow
///      selectors, so the placement of this hook is not checked on-chain. Without this hook on `execute`, or without
///      ALPHA_ROLE for the entry contract, the vault behaves as with the old hook.
contract HyperCorePendingSafeActionPreHook is IPreHook {
    /// @notice Entry contract whose `execute` calls pass this hook while a transfer is pending.
    address public immutable PENDING_SAFE_EXECUTOR;

    /// @notice The constructor was given the zero address as the entry contract.
    error HyperCorePendingSafeActionPreHookZeroExecutor();

    /// @notice The constructor was given an entry contract address that holds no code (an EOA or an undeployed address).
    /// @param executor The address passed to the constructor.
    error HyperCorePendingSafeActionPreHookExecutorWithoutCode(address executor);

    /// @notice The hook was run under a selector it must not be wired on.
    error HyperCorePreHookWrongSelector(bytes4 selector);

    /// @notice Sets the entry contract. Reverts `HyperCorePendingSafeActionPreHookZeroExecutor` for the zero address
    ///         and `HyperCorePendingSafeActionPreHookExecutorWithoutCode` for an address without code (an EOA).
    /// @dev The constructor does not check what the contract is: any address that holds code is accepted, a Safe
    ///      included, and the hook then lets every batch sent by that address through while a transfer is pending.
    ///      Reading `PENDING_SAFE_EXECUTOR()` and its codehash at deployment is therefore mandatory.
    /// @param pendingSafeExecutor_ Address of the `HyperCorePendingSafeExecutor` entry contract, not zero.
    constructor(address pendingSafeExecutor_) {
        if (pendingSafeExecutor_ == address(0)) {
            revert HyperCorePendingSafeActionPreHookZeroExecutor();
        }
        if (pendingSafeExecutor_.code.length == 0) {
            revert HyperCorePendingSafeActionPreHookExecutorWithoutCode(pendingSafeExecutor_);
        }
        PENDING_SAFE_EXECUTOR = pendingSafeExecutor_;
    }

    /// @notice Pre-hook entry point called by the vault for the selector being executed.
    /// @dev Steps: wrong-selector check, settlement latch, no pending record -> return, `execute` from
    ///      `PENDING_SAFE_EXECUTOR` -> return, otherwise `HyperCoreActionPending`. See the contract notes for why the
    ///      settlement is latched before the caller check.
    /// @param selector_ Selector of the vault function that triggered the pre-hook.
    function run(bytes4 selector_) external {
        if (
            selector_ == PlasmaVault.deposit.selector ||
            selector_ == PlasmaVault.depositWithPermit.selector ||
            selector_ == PlasmaVault.mint.selector ||
            selector_ == PlasmaVault.withdraw.selector ||
            selector_ == PlasmaVault.redeem.selector ||
            selector_ == PlasmaVault.redeemFromRequest.selector
        ) {
            revert HyperCorePreHookWrongSelector(selector_);
        }

        HyperCorePendingLib.settleIfReady();

        if (!HyperCorePendingLib.isActionPending()) return;

        if (selector_ == PlasmaVault.execute.selector && msg.sender == PENDING_SAFE_EXECUTOR) return;

        HyperCorePendingLib.requireNotPendingAction();
    }
}
