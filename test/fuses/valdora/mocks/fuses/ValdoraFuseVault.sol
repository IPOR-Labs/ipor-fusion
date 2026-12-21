// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVaultMock} from "test/fuses/PlasmaVaultMock.sol";
import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {ValdoraExecutorStorageLib} from "contracts/fuses/valdora/lib/ValdoraExecutorStorageLib.sol";

/// @title ValdoraFuseVault
/// @notice PlasmaVaultMock with views over the Valdora storage of the vault, so unit tests can read the tracked
///         request list and the executor address after a fuse ran through `execute`
contract ValdoraFuseVault is PlasmaVaultMock {
    constructor() PlasmaVaultMock(address(0), address(0)) {}

    function trackedRequestIds(address valdoraVault_) external view returns (uint64[] memory) {
        return ValdoraPendingRequestsStorageLib.getRequestIds(valdoraVault_);
    }

    function isTracked(address valdoraVault_, uint64 requestId_) external view returns (bool) {
        return ValdoraPendingRequestsStorageLib.contains(valdoraVault_, requestId_);
    }

    function executorAddress() external view returns (address) {
        return ValdoraExecutorStorageLib.getExecutor();
    }
}
