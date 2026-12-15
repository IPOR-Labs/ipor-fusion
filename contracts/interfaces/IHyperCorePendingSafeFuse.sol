// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IHyperCorePendingSafeFuse
/// @author IPOR Labs
/// @notice Marker a fuse implements to declare which of its entry functions reduce risk and may therefore run while a
///         HyperCore transfer is pending (IL-9778).
/// @dev While a HyperCore transfer is in flight the pending pre-hook blocks every `PlasmaVault.execute`, except a call
///      made by the `HyperCorePendingSafeExecutor`. That executor forwards a batch only when every action's fuse
///      answers `true` here for the selector in the action data. The pre-hook receives only the vault selector and
///      cannot see the batch, and a selector or a market id alone cannot tell a safe entry from an unsafe one (for
///      example `HyperlendSupplyFuse.enter` and `HyperlendBorrowFuse.enter` share a selector), so the answer comes
///      from the fuse code itself, like the capital-flow hook marker of `HyperCoreHookWiringLib`.
///
///      Rules for implementers:
///      - Answer `true` only for an entry function that cannot open, increase or move exposure while a transfer is
///        pending (a reduce-only order, a cancel, a repay, a collateral top-up). Answer `false` for every other
///        selector, including transient variants and `instantWithdraw`.
///      - The function is `pure`: the answer depends on the selector only, never on vault state or on the action
///        arguments. Any argument-level rule (for example the reduce-only side check of the order fuses) is enforced
///        by the fuse's own entry function at execution time.
///      - A marked entry function must not hand control to a contract that calls back into the vault. The executor
///        checks the markers only in the top-level batch; actions that run from a callback (`executeInternal` through
///        a registered callback handler) are not checked.
///      - The marker is trust in the fuse code: a fuse that marks an unsafe entry opens it in the window on every
///        vault that adds the fuse. A fuse without this function, or one that answers anything other than an exact
///        32-byte `true`, is treated as "not safe" by the executor.
interface IHyperCorePendingSafeFuse {
    /// @notice Whether the fuse entry function identified by `selector_` may run while a HyperCore transfer is pending
    /// @param selector_ The 4-byte selector of the fuse function, i.e. the first four bytes of `FuseAction.data`
    /// @return True only for the entry functions this fuse declares pending-safe
    function isHyperCorePendingSafe(bytes4 selector_) external pure returns (bool);
}
