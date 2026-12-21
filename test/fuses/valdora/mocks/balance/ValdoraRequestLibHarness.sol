// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ValdoraRequestLib} from "contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";

/// @title ValdoraRequestLibHarness
/// @notice Exposes the internal functions of ValdoraRequestLib; address(this) plays the PlasmaVault
contract ValdoraRequestLibHarness {
    function addRequest(address valdoraVault_, uint64 requestId_) external {
        ValdoraPendingRequestsStorageLib.add(valdoraVault_, requestId_);
    }

    function getRequestIds(address valdoraVault_) external view returns (uint64[] memory) {
        return ValdoraPendingRequestsStorageLib.getRequestIds(valdoraVault_);
    }

    function getOpenAssetAmount(
        address valdoraVault_,
        uint64 requestId_,
        address executor_
    ) external view returns (bool isOpen, uint256 assetAmount) {
        return ValdoraRequestLib.getOpenAssetAmount(valdoraVault_, requestId_, executor_);
    }

    function prune(address valdoraVault_, address executor_) external {
        ValdoraRequestLib.prune(valdoraVault_, executor_);
    }
}
