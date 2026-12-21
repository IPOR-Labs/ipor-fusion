// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IValdoraVault, ValdoraRedemptionRequest} from "../ext/IValdoraVault.sol";
import {ValdoraPendingRequestsStorageLib} from "./ValdoraPendingRequestsStorageLib.sol";
import {
    VALDORA_REQUEST_STATUS_PENDING,
    VALDORA_REQUEST_STATUS_FULFILLED,
    VALDORA_REQUEST_STATUS_REJECTED,
    VALDORA_REQUEST_STATUS_CANCELLED
} from "./ValdoraConstants.sol";

/// @title ValdoraRequestLib
/// @notice The single rule that classifies a tracked Valdora redemption request, shared by the valuation in
///         ValdoraBalanceFuse and by the pruning of the tracked list in the action fuses
/// @dev Runs in PlasmaVault's delegatecall context. For a request id from the tracked list, the record returned by
///      the Valdora vault has exactly three outcomes:
///      - open: `user == executor` and status Pending; the recorded `assetAmount` is part of the vault value and the
///        id stays in the list;
///      - closed: `user == executor` and status Fulfilled, Rejected or Cancelled; the amount is not counted and pruning
///        removes the id;
///      - anything else reverts with a named error: a record whose `user` is not the executor (including the all-zero
///        record Valdora returns for an unknown id, whose zero status would otherwise read as Pending) or a status
///        unknown to this library (for example one added by a Valdora upgrade, which may still be an unsettled claim).
///      A revert stops both the valuation (so the market refresh reverts instead of silently understating the value)
///      and the pruning (so no id disappears from the list).
/// @author IPOR Labs
library ValdoraRequestLib {
    /// @notice Emitted for every closed request id removed from the tracked list
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the removed request
    /// @param status Final status of the request read from the Valdora vault (Fulfilled, Rejected or Cancelled)
    event ValdoraRequestPruned(address valdoraVault, uint64 requestId, uint8 status);

    /// @notice Thrown when the Valdora record of a tracked request id has a `user` other than the executor
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the tracked request
    /// @param user The `user` field of the record (address(0) for an all-zero record)
    error ValdoraRequestLibRequestNotOwned(address valdoraVault, uint64 requestId, address user);

    /// @notice Thrown when the Valdora record of a tracked request id has a status unknown to this library
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the tracked request
    /// @param status The `status` field of the record
    error ValdoraRequestLibUnknownRequestStatus(address valdoraVault, uint64 requestId, uint8 status);

    /// @notice Classifies a tracked request id and returns the asset amount it still represents
    /// @dev Reverts with ValdoraRequestLibRequestNotOwned or ValdoraRequestLibUnknownRequestStatus for a record that is
    ///      neither open nor closed. Callers must not catch these errors.
    /// @param valdoraVault_ Address of the Valdora vault
    /// @param requestId_ Id of a request from the tracked list
    /// @param executor_ Address of the ValdoraExecutor (the requester of every tracked request)
    /// @return isOpen True when the request is Pending
    /// @return assetAmount Asset amount recorded by Valdora for an open request (asset decimals), zero when closed
    function getOpenAssetAmount(
        address valdoraVault_,
        uint64 requestId_,
        address executor_
    ) internal view returns (bool isOpen, uint256 assetAmount) {
        (uint8 status, uint256 recordedAssetAmount) = _classify(valdoraVault_, requestId_, executor_);
        if (status == VALDORA_REQUEST_STATUS_PENDING) {
            isOpen = true;
            assetAmount = recordedAssetAmount;
        }
    }

    /// @notice Removes every closed request id from the tracked list of a Valdora vault
    /// @dev Walks the list from the end and removes only closed entries, emitting ValdoraRequestPruned for each.
    ///      Open entries stay. If any entry is neither open nor closed, the rule error reverts the whole call, so no
    ///      entry is removed.
    /// @param valdoraVault_ Address of the Valdora vault
    /// @param executor_ Address of the ValdoraExecutor (the requester of every tracked request)
    function prune(address valdoraVault_, address executor_) internal {
        uint64[] memory requestIds = ValdoraPendingRequestsStorageLib.getRequestIds(valdoraVault_);
        uint256 length = requestIds.length;

        uint64 requestId;
        uint8 status;
        for (uint256 i = length; i > 0; ) {
            unchecked {
                --i;
            }
            requestId = requestIds[i];
            (status, ) = _classify(valdoraVault_, requestId, executor_);
            if (status != VALDORA_REQUEST_STATUS_PENDING) {
                ValdoraPendingRequestsStorageLib.remove(valdoraVault_, requestId);
                emit ValdoraRequestPruned(valdoraVault_, requestId, status);
            }
        }
    }

    /// @dev Reads the Valdora record of a tracked id and applies the rule. Returns the status (Pending or one of the
    ///      three closed statuses) and the recorded asset amount; reverts for any other record.
    function _classify(
        address valdoraVault_,
        uint64 requestId_,
        address executor_
    ) private view returns (uint8 status, uint256 assetAmount) {
        ValdoraRedemptionRequest memory record = IValdoraVault(valdoraVault_).request(requestId_);

        if (record.user != executor_) {
            revert ValdoraRequestLibRequestNotOwned(valdoraVault_, requestId_, record.user);
        }

        status = record.status;
        if (
            status != VALDORA_REQUEST_STATUS_PENDING &&
            status != VALDORA_REQUEST_STATUS_FULFILLED &&
            status != VALDORA_REQUEST_STATUS_REJECTED &&
            status != VALDORA_REQUEST_STATUS_CANCELLED
        ) {
            revert ValdoraRequestLibUnknownRequestStatus(valdoraVault_, requestId_, status);
        }

        assetAmount = record.assetAmount;
    }
}
