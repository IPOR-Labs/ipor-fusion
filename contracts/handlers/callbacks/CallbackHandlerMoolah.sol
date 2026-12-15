// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {CallbackData} from "../../libraries/CallbackHandlerLib.sol";

/// @title Callback handler for the Lista Lending core (Moolah) on BNB Chain
/// @notice Returns the `CallbackData` of the `onMoolahFlashLoan` callback that Moolah sends to a Plasma Vault during a
///         flash loan; the vault (`CallbackHandlerLib.handleCallback`) then runs its inner fuse actions and its one
///         token approval, which lets Moolah pull the repayment
/// @dev Moolah is a Morpho Blue fork with renamed callbacks: its `flashLoan` calls `onMoolahFlashLoan(uint256,bytes)`
///      (selector 0x13a1a562), not `onMorphoFlashLoan(uint256,bytes)` (0x31f57072), so the Morpho handler cannot be
///      registered for it. Register per vault with `updateCallbackHandler(handler, Moolah, 0x13a1a562)`.
/// @dev Only the flash-loan callback is implemented. The other Moolah callbacks (`onMoolahSupply`,
///      `onMoolahSupplyCollateral`, `onMoolahRepay`, `onMoolahLiquidate`) are not: no Lista Lending fuse passes
///      callback data to `supply`, `supplyCollateral` or `repay`, and none calls `liquidate`.
/// @dev Moolah calls `onMoolahFlashLoan` on the account that called `flashLoan`, every time and with the `data` that
///      account passed, so with the registration above the callback reaches the vault only from a flash loan the vault
///      started itself (ListaLendingFlashLoanFuse during `execute`). The handler only decodes the payload. Stateless;
///      the vault calls it with CALL.
contract CallbackHandlerMoolah {
    /// @notice Callback called by Moolah when a flash loan occurs
    /// @dev Moolah calls it after transferring `assets_` to the vault and pulls back exactly `assets_` afterwards; the
    ///      returned approval is the one that lets Moolah pull the repayment
    /// @param assets_ The amount of assets that was flash loaned (unused, the payload carries the approval amount)
    /// @param data_ ABI-encoded `CallbackData`, the `data` passed to `flashLoan`
    /// @return The decoded `CallbackData`, executed by the vault
    //solhint-disable-next-line
    function onMoolahFlashLoan(uint256 assets_, bytes calldata data_) external pure returns (CallbackData memory) {
        return abi.decode(data_, (CallbackData));
    }
}
