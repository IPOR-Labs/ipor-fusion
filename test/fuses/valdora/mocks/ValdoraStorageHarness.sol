// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {ValdoraExecutorStorageLib} from "contracts/fuses/valdora/lib/ValdoraExecutorStorageLib.sol";

/// @title ValdoraStorageHarness
/// @notice Exposes the internal functions of both Valdora storage libraries; address(this) plays the PlasmaVault
///         (the libraries write to the storage of the contract that runs them).
contract ValdoraStorageHarness {
    function addRequest(address valdoraVault_, uint64 requestId_) external {
        ValdoraPendingRequestsStorageLib.add(valdoraVault_, requestId_);
    }

    function removeRequest(address valdoraVault_, uint64 requestId_) external {
        ValdoraPendingRequestsStorageLib.remove(valdoraVault_, requestId_);
    }

    function getRequestIds(address valdoraVault_) external view returns (uint64[] memory) {
        return ValdoraPendingRequestsStorageLib.getRequestIds(valdoraVault_);
    }

    function containsRequest(address valdoraVault_, uint64 requestId_) external view returns (bool) {
        return ValdoraPendingRequestsStorageLib.contains(valdoraVault_, requestId_);
    }

    function getExecutor() external view returns (address) {
        return ValdoraExecutorStorageLib.getExecutor();
    }

    function getOrCreateExecutor(address plasmaVault_) external returns (address) {
        return ValdoraExecutorStorageLib.getOrCreateExecutor(plasmaVault_);
    }
}
