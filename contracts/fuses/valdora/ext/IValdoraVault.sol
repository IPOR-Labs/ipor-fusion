// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @notice Redemption request record as stored by a Valdora vault. Field order mirrors the Valdora vault.
/// @dev `status` is decoded as uint8 on purpose, so that a status added by a Valdora upgrade does not panic on enum decoding.
struct ValdoraRedemptionRequest {
    /// @dev Request id assigned by the Valdora vault
    uint64 id;
    /// @dev Account that requested the redemption (the executor for requests created by the fuses)
    address user;
    /// @dev Amount of Valdora shares burned for the request, in share decimals
    uint256 shares;
    /// @dev Asset amount fixed for the request at creation, in asset decimals
    uint256 assetAmount;
    /// @dev NAV per share recorded when the request was created, 18 decimals
    uint256 originalNav;
    /// @dev Creation time of the request, in seconds since the Unix epoch
    uint64 timestamp;
    /// @dev Request status: 0 Pending, 1 Fulfilled, 2 Rejected, 3 Cancelled
    uint8 status;
    /// @dev Approval time, in seconds since the Unix epoch; zero while the request is not approved
    uint64 approvedAt;
    /// @dev Redeem manager that approved the request; zero address while the request is not approved
    address approvedBy;
    /// @dev NAV per share used for the payout when `hasOverride` is true, 18 decimals
    uint256 overrideNav;
    /// @dev True when the approval used `overrideNav` instead of the NAV of the request
    bool hasOverride;
}

/// @title IValdoraVault
/// @notice Minimal interface of a Valdora vault used by the Valdora fuses and the executor
/// @dev The vault is itself the share token (ERC20), `balanceOf` and `decimals` are read through IERC20 / IERC20Metadata.
interface IValdoraVault {
    /// @notice Asset accepted by the vault
    function asset() external view returns (address);

    /// @notice Vault type, 1 means externally managed (redemptions go through requests); decoded as uint8
    function vaultType() external view returns (uint8);

    /// @notice Deposit the asset and mint shares to the caller
    /// @param amount_ Amount of the asset
    /// @return shares Shares reported by the vault (may differ from the minted amount on the first deposit)
    function deposit(uint256 amount_) external returns (uint256 shares);

    /// @notice Burn shares and create a redemption request
    /// @param shares_ Amount of shares to redeem
    /// @return requestId Id of the created request
    /// @return assetAmount Asset amount fixed for the request at the current rate
    function requestRedeem(uint256 shares_) external returns (uint64 requestId, uint256 assetAmount);

    /// @notice Cancel a pending redemption request, the shares are minted back to the requester
    /// @param requestId_ Id of the request
    function cancelRedeem(uint64 requestId_) external;

    /// @notice Convert a share amount to the asset amount at the current rate
    function assetForShares(uint256 shares_) external view returns (uint256);

    /// @notice Redemption request by id; an unknown id returns an all-zero record
    function request(uint64 requestId_) external view returns (ValdoraRedemptionRequest memory);
}
