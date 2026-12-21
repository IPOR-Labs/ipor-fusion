// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @dev Vault type value of a Valdora vault whose redemptions are handled through requests (externally managed)
uint8 constant VALDORA_VAULT_TYPE_EXTERNALLY_MANAGED = 1;

/// @dev Redemption request status: waiting for approval
uint8 constant VALDORA_REQUEST_STATUS_PENDING = 0;
/// @dev Redemption request status: approved and paid out
uint8 constant VALDORA_REQUEST_STATUS_FULFILLED = 1;
/// @dev Redemption request status: rejected, shares minted back
uint8 constant VALDORA_REQUEST_STATUS_REJECTED = 2;
/// @dev Redemption request status: cancelled by the requester, shares minted back
uint8 constant VALDORA_REQUEST_STATUS_CANCELLED = 3;

/// @dev Maximum number of tracked redemption requests per Valdora vault; bounds the cost of a market refresh
uint256 constant VALDORA_MAX_PENDING_REQUESTS = 10;
