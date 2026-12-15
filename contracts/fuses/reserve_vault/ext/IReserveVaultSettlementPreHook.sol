// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IReserveVaultSettlementPreHook
/// @notice Interface of the pre-hook that settles the shares of reserve vaults in a member vault before every
///         share-priced call, with the events, errors and the read-only preview of that settlement.
interface IReserveVaultSettlementPreHook {
    /// @notice Read-only view of what a settlement would do on the cached market balances, without refreshing them.
    /// @dev Arrays are index-aligned and list each reserve vault once (addresses that decode to an already listed
    ///      reserve vault are skipped).
    struct SettlementPreview {
        /// @dev Total assets of the member vault used for pricing.
        uint256 totalAssets;
        /// @dev Sum of the principals of all listed reserve vaults.
        uint256 totalPrincipal;
        /// @dev Shares held by accounts that are not reserve vaults.
        uint256 otherShares;
        /// @dev Share scale multiplier of the member vault.
        uint256 shareScale;
        /// @dev True when the total assets do not cover the total principal.
        bool insolvent;
        /// @dev True when the settlement result would not fit the share count bound; shares stay unchanged then.
        bool limitReached;
        /// @dev Reserve vaults granted as substrates of the settlement market.
        address[] reserveVaults;
        /// @dev Principal of each reserve vault.
        uint256[] principals;
        /// @dev Current share balance of each reserve vault.
        uint256[] currentShares;
        /// @dev Share balance each reserve vault would hold after the settlement.
        uint256[] targetShares;
    }

    /// @notice Emitted when a settlement changes the share balance of a reserve vault.
    /// @param version Address of the hook implementation that settled.
    /// @param reserveVault Reserve vault whose shares changed.
    /// @param principal Principal of the reserve vault in the member vault.
    /// @param sharesBefore Shares of the reserve vault before the settlement.
    /// @param sharesAfter Shares of the reserve vault after the settlement.
    /// @param totalAssets Total assets of the member vault the settlement was computed on.
    /// @param insolvent True when the settlement ran in the insolvent branch.
    event ReserveVaultSettlementPreHookSettled(
        address version,
        address reserveVault,
        uint256 principal,
        uint256 sharesBefore,
        uint256 sharesAfter,
        uint256 totalAssets,
        bool insolvent
    );

    /// @notice The hook was run under a selector it must not be wired on.
    /// @param selector Selector the hook was called with.
    error ReserveVaultSettlementPreHookWrongSelector(bytes4 selector);

    /// @notice The member vault is insolvent towards its reserve vaults, so only reserve vaults may take assets out.
    /// @param totalAssets Total assets of the member vault.
    /// @param totalPrincipal Sum of the principals of the reserve vaults.
    error ReserveVaultSettlementPreHookMemberInsolvent(uint256 totalAssets, uint256 totalPrincipal);

    /// @notice The settlement result would not fit the share count bound, so the call is refused.
    error ReserveVaultSettlementPreHookShareCountLimit();

    /// @notice The version address given to the constructor is zero.
    error ReserveVaultSettlementPreHookZeroVersion();

    /// @notice The market id given to the constructor is zero.
    error ReserveVaultSettlementPreHookZeroMarketId();

    /// @notice The inner pre-hook given to the constructor is not zero and has no code.
    /// @param innerPreHook Address given as the inner pre-hook.
    error ReserveVaultSettlementPreHookInnerNotContract(address innerPreHook);

    /// @notice Marker identifying the reserve vault settlement hook; read by the wiring check of the supply fuse.
    /// @return Constant marker value.
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32);

    /// @notice Principal that a reserve vault has lent to a member vault, read in the reserve vault's own context.
    /// @param memberVault_ Member vault the principal is recorded for.
    /// @return Principal in the member vault's asset.
    function readPrincipal(address memberVault_) external view returns (uint256);

    /// @notice Previews the settlement on the cached market balances, without refreshing them.
    /// @return Preview of the settlement.
    function previewSettlement() external view returns (SettlementPreview memory);

    /// @notice Address of the hook implementation, used as the version in events and reads.
    /// @return Version address.
    function VERSION() external view returns (address);

    /// @notice Market id whose substrates list the reserve vaults.
    /// @return Market id.
    function MARKET_ID() external view returns (uint256);

    /// @notice Pre-hook run first by delegatecall, zero when the member vault has none.
    /// @return Address of the inner pre-hook.
    function INNER_PRE_HOOK() external view returns (address);
}
