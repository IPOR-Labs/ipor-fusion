// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IReserveVaultMemberVault
/// @notice The part of a member vault (a Plasma Vault whose reserve vault lends to it) that the reserve vault fuses read
///         from the outside.
interface IReserveVaultMemberVault {
    /// @notice Pre-hook implementation wired on the member vault for a function selector.
    /// @param selector_ Selector of the vault function the hook runs for.
    /// @return Address of the pre-hook implementation, zero when none is set.
    function getPreHookImplementation(bytes4 selector_) external view returns (address);

    /// @notice Address of the contract that holds the shared Plasma Vault logic the vault delegates to.
    /// @return Address of the base contract.
    function PLASMA_VAULT_BASE() external view returns (address);
}
