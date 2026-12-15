// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import {AuthorityUtils} from "@openzeppelin/contracts/access/manager/AuthorityUtils.sol";
import {IPlasmaVault, FuseAction} from "../../interfaces/IPlasmaVault.sol";
import {IHyperCorePendingSafeFuse} from "../../interfaces/IHyperCorePendingSafeFuse.sol";

/// @title HyperCorePendingSafeExecutor
/// @author IPOR Labs
/// @notice Stateless entry contract that forwards a batch of risk-reducing fuse actions to `PlasmaVault.execute`, so
///         that Alpha can reduce or close a perp position, cancel an order, or repay and top up collateral on
///         Hyperlend while a HyperCore transfer is pending (IL-9778).
/// @dev Why it exists: a pre-hook receives only the vault selector (`PreHooksHandler`), so the pending pre-hook cannot
///      see which actions an `execute` batch contains. This contract inspects the batch instead, and the pending-safe
///      pre-hook (`HyperCorePendingSafeActionPreHook`) lets `execute` through while a transfer is pending only when
///      the direct caller of the vault is this contract. Every other `execute` is refused in the window as before.
///
///      Checks, in order: (1) the batch is not empty; (2) the caller could itself call `execute` on `vault_` right now,
///      i.e. the vault's authority answers `canCall(msg.sender, vault_, execute)` with `immediate == true` (the same
///      question the vault asks in `_checkCanCall`, through `AuthorityUtils.canCallWithDelay`); (3) every action
///      carries at least a 4-byte selector and its fuse answers an exact 32-byte `true` to
///      `IHyperCorePendingSafeFuse.isHyperCorePendingSafe(selector)`. One action without the marker rejects the whole
///      batch. The batch is then forwarded unchanged to `IPlasmaVault(vault_).execute`.
///
///      Setup and permissions:
///      - One deployment per chain serves every vault. The vault's atomist grants this contract `ALPHA_ROLE` with no
///        execution delay. That does not widen anyone's permissions: only a caller who already holds the right to call
///        `execute` on that vault without delay can use it, and only for the marked subset of actions. Revoking the
///        caller's role takes effect on the next call, because the check runs on every call.
///      - A role with an execution delay (scheduled operations) is not supported: `immediate` is `false` and the call
///        reverts. Calls relayed through a ContextManager are not supported either: this contract checks the raw
///        `msg.sender` and is not a context client.
///      - The contract also works when no transfer is pending. It then forwards the same marked subset of actions,
///        which gives nothing over a direct `execute`. It does not read the pending state.
///
///      Trust: the decision rests in the code of the fuses that implement the marker. A fuse added by the fuse manager
///      that marks an unsafe entry opens that entry in the window. The fuse address comes from calldata, but this
///      contract only `staticcall`s its marker; whether the fuse runs at all is decided by the vault (`isFuseSupported`
///      in `PlasmaVault.execute`), and the whole transaction is atomic, so this contract does not repeat that check.
///      A fake `vault_` gains nothing: this contract holds no funds and no state, and its role only acts on a vault
///      that granted it, for a caller who holds `execute` rights there.
///
///      Events: `PlasmaVault.ExecuteFinished` reports this contract as the sender; the original caller is in
///      `HyperCorePendingSafeExecutorExecuted`.
///
///      No constructor, storage, owner, settings, `receive` or `fallback`.
contract HyperCorePendingSafeExecutor {
    /// @notice Emitted after a batch has been forwarded to the vault and executed
    /// @param caller The original caller of this contract
    /// @param vault The PlasmaVault that executed the batch
    /// @param callsCount The number of fuse actions in the batch
    event HyperCorePendingSafeExecutorExecuted(address caller, address vault, uint256 callsCount);

    /// @notice Thrown when the caller cannot call `execute` on the vault right now (no role, a role with an execution
    ///         delay, or a closed vault target)
    /// @param caller The caller of this contract
    /// @param vault The vault passed to `execute`
    error HyperCorePendingSafeExecutorCallerNotAuthorized(address caller, address vault);

    /// @notice Thrown when the batch has no actions
    error HyperCorePendingSafeExecutorEmptyCalls();

    /// @notice Thrown when an action's data is shorter than a 4-byte selector
    /// @param index The index of the action in the batch
    error HyperCorePendingSafeExecutorCallDataTooShort(uint256 index);

    /// @notice Thrown when an action's fuse does not declare its selector pending-safe
    /// @param index The index of the action in the batch
    /// @param fuse The fuse address of the action
    /// @param selector The selector taken from the action data
    error HyperCorePendingSafeExecutorActionNotAllowed(uint256 index, address fuse, bytes4 selector);

    /// @notice Forwards a batch of pending-safe fuse actions to `vault_.execute`
    /// @dev Reverts with `HyperCorePendingSafeExecutorEmptyCalls`, `HyperCorePendingSafeExecutorCallerNotAuthorized`,
    ///      `HyperCorePendingSafeExecutorCallDataTooShort` or `HyperCorePendingSafeExecutorActionNotAllowed`, in this
    ///      order of checks; otherwise any revert of the vault (access control, pre-hook, fuse) bubbles up. A `vault_`
    ///      without code reverts when its authority is read.
    /// @param vault_ The PlasmaVault to execute on; it must have granted `ALPHA_ROLE` to this contract
    /// @param calls_ The fuse actions, forwarded unchanged
    function execute(address vault_, FuseAction[] calldata calls_) external {
        uint256 callsCount = calls_.length;
        if (callsCount == 0) {
            revert HyperCorePendingSafeExecutorEmptyCalls();
        }

        (bool immediate, ) = AuthorityUtils.canCallWithDelay(
            IAccessManaged(vault_).authority(),
            msg.sender,
            vault_,
            IPlasmaVault.execute.selector
        );
        if (!immediate) {
            revert HyperCorePendingSafeExecutorCallerNotAuthorized(msg.sender, vault_);
        }

        for (uint256 i; i < callsCount; ++i) {
            if (calls_[i].data.length < 4) {
                revert HyperCorePendingSafeExecutorCallDataTooShort(i);
            }
            bytes4 selector = bytes4(calls_[i].data[0:4]);
            if (!_isPendingSafe(calls_[i].fuse, selector)) {
                revert HyperCorePendingSafeExecutorActionNotAllowed(i, calls_[i].fuse, selector);
            }
        }

        IPlasmaVault(vault_).execute(calls_);

        emit HyperCorePendingSafeExecutorExecuted(msg.sender, vault_, callsCount);
    }

    /// @dev Low-level `staticcall` of the marker: an address without code, a revert, or any answer other than exactly
    ///      32 bytes equal to 1 means "not safe". A high-level call or `try/catch` would revert instead of answering
    ///      "no" for an address without code or a short return, and decoding as `bool` would revert for a value above 1.
    function _isPendingSafe(address fuse_, bytes4 selector_) private view returns (bool) {
        (bool ok, bytes memory ret) = fuse_.staticcall(
            abi.encodeCall(IHyperCorePendingSafeFuse.isHyperCorePendingSafe, (selector_))
        );
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }
}
