// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

/// @title IMoonwellHealthCheckBalanceFuse
/// @notice Marker of a Moonwell balance fuse that runs the deferred health factor check of its market at the end of
///         `PlasmaVault.execute` (MoonwellPositionLib.finishDeferredCheck)
/// @dev The Moonwell supply, borrow and enable-market fuses defer their health factor check to the end of an execute
///      only when the balance fuse registered for their market answers this call with true. With any other balance
///      fuse (an older Moonwell balance fuse, none, or one that reverts) they check immediately after the action.
interface IMoonwellHealthCheckBalanceFuse {
    /// @notice Whether this balance fuse runs the deferred health factor check when the vault refreshes its market
    ///         after `executeFinished()`
    /// @return True for a balance fuse that calls MoonwellPositionLib.finishDeferredCheck in `balanceOf()`
    function supportsHealthFactorCheckAfterExecute() external view returns (bool);
}
