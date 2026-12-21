// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {VALDORA_MAX_PENDING_REQUESTS} from "./ValdoraConstants.sol";

/// @title ValdoraPendingRequestsStorageLib
/// @notice ERC-7201 namespaced storage library for tracking the pending Valdora redemption requests of the executor
/// @dev Runs in PlasmaVault's delegatecall context. The list of request ids is kept separately for every Valdora vault
///      address and holds at most VALDORA_MAX_PENDING_REQUESTS entries.
library ValdoraPendingRequestsStorageLib {
    /// @notice Thrown when the request id is already tracked for the Valdora vault
    /// @param valdoraVault The Valdora vault address
    /// @param requestId The request id that is already tracked
    error ValdoraPendingRequestsStorageLibRequestAlreadyExists(address valdoraVault, uint64 requestId);

    /// @notice Thrown when the request id to remove is not tracked for the Valdora vault
    /// @param valdoraVault The Valdora vault address
    /// @param requestId The request id that was not found
    error ValdoraPendingRequestsStorageLibRequestNotFound(address valdoraVault, uint64 requestId);

    /// @notice Thrown when the list of the Valdora vault already holds the maximum number of tracked request ids
    /// @param valdoraVault The Valdora vault address
    /// @param limit The maximum number of tracked request ids per Valdora vault
    error ValdoraPendingRequestsStorageLibLimitExceeded(address valdoraVault, uint256 limit);

    /// @dev keccak256(abi.encode(uint256(keccak256("io.ipor.valdora.PendingRequests")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VALDORA_PENDING_REQUESTS_SLOT =
        0xb4f17e213770fefe08ac455a6007b3762a51e8af69b2e0583d316da2af93f400;

    /// @custom:storage-location erc7201:io.ipor.valdora.PendingRequests
    struct ValdoraPendingRequestsStorage {
        /// @dev Mapping from Valdora vault address to the ids of the tracked redemption requests
        mapping(address valdoraVault => uint64[] requestIds) requestIds;
    }

    /// @notice Adds a request id to the list of a Valdora vault
    /// @param valdoraVault_ The Valdora vault address
    /// @param requestId_ The request id returned by requestRedeem
    /// @dev Reverts when the id is already tracked or when the list already holds VALDORA_MAX_PENDING_REQUESTS ids
    function add(address valdoraVault_, uint64 requestId_) internal {
        uint64[] storage ids = _getStorage().requestIds[valdoraVault_];
        uint256 length = ids.length;

        for (uint256 i; i < length; ) {
            if (ids[i] == requestId_) {
                revert ValdoraPendingRequestsStorageLibRequestAlreadyExists(valdoraVault_, requestId_);
            }
            unchecked {
                ++i;
            }
        }

        if (length >= VALDORA_MAX_PENDING_REQUESTS) {
            revert ValdoraPendingRequestsStorageLibLimitExceeded(valdoraVault_, VALDORA_MAX_PENDING_REQUESTS);
        }

        ids.push(requestId_);
    }

    /// @notice Removes a request id from the list of a Valdora vault
    /// @param valdoraVault_ The Valdora vault address
    /// @param requestId_ The request id to remove
    /// @dev Reverts when the id is not tracked. Uses swap-and-pop, so the order of the list is not preserved.
    function remove(address valdoraVault_, uint64 requestId_) internal {
        uint64[] storage ids = _getStorage().requestIds[valdoraVault_];
        uint256 length = ids.length;

        for (uint256 i; i < length; ) {
            if (ids[i] == requestId_) {
                ids[i] = ids[length - 1];
                ids.pop();
                return;
            }
            unchecked {
                ++i;
            }
        }

        revert ValdoraPendingRequestsStorageLibRequestNotFound(valdoraVault_, requestId_);
    }

    /// @notice Gets the tracked request ids of a Valdora vault
    /// @param valdoraVault_ The Valdora vault address
    /// @return Array of tracked request ids
    function getRequestIds(address valdoraVault_) internal view returns (uint64[] memory) {
        return _getStorage().requestIds[valdoraVault_];
    }

    /// @notice Checks whether a request id is tracked for a Valdora vault
    /// @param valdoraVault_ The Valdora vault address
    /// @param requestId_ The request id to look for
    /// @return True if the id is tracked
    function contains(address valdoraVault_, uint64 requestId_) internal view returns (bool) {
        uint64[] storage ids = _getStorage().requestIds[valdoraVault_];
        uint256 length = ids.length;
        for (uint256 i; i < length; ) {
            if (ids[i] == requestId_) {
                return true;
            }
            unchecked {
                ++i;
            }
        }
        return false;
    }

    /// @notice Gets the storage pointer for the Valdora pending requests
    function _getStorage() private pure returns (ValdoraPendingRequestsStorage storage storagePtr) {
        assembly {
            storagePtr.slot := VALDORA_PENDING_REQUESTS_SLOT
        }
    }
}
