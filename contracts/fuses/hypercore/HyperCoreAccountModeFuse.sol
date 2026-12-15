// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuseCommon.sol";
import {HyperCoreLib} from "./lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "./lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "./lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "./lib/HyperCoreValuationLib.sol";

/// @title HyperCoreAccountModeFuse
/// @author IPOR Labs
/// @notice Switches the vault's own HyperCore account to the "disabled" account abstraction mode
///         (CoreWriter action 16, set abstraction).
/// @dev Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables.
///      - The action is one-way: there is no "default" value to return to, and neither the mode nor the account can be
///        chosen by the caller. `enter()` takes no arguments, the encoder has no mode parameter, and the account is
///        always the vault itself.
///      - The emitted event and the recorded pending action prove that the action was sent, not that Core applied it.
///        Reading `userAbstraction` for the vault from the HyperCore info API before and after is mandatory.
///      - The fuse takes a valuation snapshot of market `MARKET_ID` before sending and opens a transfer-class pending
///        window afterwards, exactly like the builder fee fuse. It therefore reverts when the valuation of the market
///        reverts (NAV jump guard, missing price, missing `NavJumpFloorUsd6`) and must be used on a healthy, fully
///        configured vault.
///      - No hook wiring gate: the action creates no exposure, so a vault with unwired hooks can still set the mode.
///        On a vault without capital-flow hooks the window does not pause user deposits.
///      - No pending-safe marker (IL-9778): the fuse is not allowed in the pending-safe executor.
///      - No new substrate is read; only `Config{WindowTransferSeconds}` and what the valuation reads.
contract HyperCoreAccountModeFuse is IFuseCommon {
    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;

    /// @notice Emitted when the account mode action is sent
    /// @param version The address of the fuse version
    /// @param account The HyperCore account the action was sent for (the vault)
    /// @param mode The account abstraction mode value that was sent (always 1, disabled)
    event HyperCoreAccountModeFuseEnter(address version, address account, uint8 mode);

    /// @notice Thrown when the market ID passed to the constructor is zero
    error HyperCoreAccountModeFuseInvalidMarketId();

    /// @notice Thrown when the vault's HyperCore account does not exist yet
    error HyperCoreAccountModeFuseAccountNotActivated();

    /// @notice Thrown when the configured transfer-class window is below `MIN_WINDOW_TRANSFER_SECONDS` (2) or exceeds
    ///         `type(uint64).max`
    error HyperCoreAccountModeFuseInvalidWindow(uint240 value);

    /// @notice Constructor for HyperCoreAccountModeFuse
    /// @param marketId_ The Market ID associated with the Fuse
    constructor(uint256 marketId_) {
        if (marketId_ == 0) {
            revert HyperCoreAccountModeFuseInvalidMarketId();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Sets the vault's HyperCore account to the disabled account abstraction mode
    /// @custom:revert HyperCoreActionPending when a pending action record is open
    /// @custom:revert HyperCoreAccountModeFuseAccountNotActivated when the vault has no HyperCore account yet
    /// @custom:revert HyperCoreAccountModeFuseInvalidWindow when the configured window is out of range
    function enter() public {
        HyperCorePendingLib.requireNotPendingAction();

        if (!HyperCoreLib.coreUserExists(address(this))) {
            revert HyperCoreAccountModeFuseAccountNotActivated();
        }

        uint256 s = HyperCoreValuationLib.liveValueWad(MARKET_ID);

        uint64 window = _windowTransfer();

        bytes memory payload = HyperCoreLib.encodeSetAbstractionDisabled(address(this));
        HyperCoreLib.sendRawAction(payload);

        HyperCorePendingLib.enqueue(s, window, HyperCoreLib.ACTION_SET_ABSTRACTION, keccak256(payload));

        emit HyperCoreAccountModeFuseEnter(VERSION, address(this), HyperCoreLib.ABSTRACTION_DISABLED);
    }

    /// @dev Reads the configured transfer-class settlement window; defaults to 2 seconds when unset. A configured value
    ///      below `HyperCorePendingLib.MIN_WINDOW_TRANSFER_SECONDS` (2) reverts, as in every HyperCore fuse that reads
    ///      `Config{WindowTransferSeconds}`.
    function _windowTransfer() internal view returns (uint64) {
        (bool set, uint240 value) = HyperCoreSubstrateLib.getConfig(
            MARKET_ID,
            HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds
        );
        if (!set) {
            return 2;
        }
        if (value < HyperCorePendingLib.MIN_WINDOW_TRANSFER_SECONDS || value > type(uint64).max) {
            revert HyperCoreAccountModeFuseInvalidWindow(value);
        }
        return uint64(value);
    }
}
