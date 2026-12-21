// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {ValdoraExecutor} from "../ValdoraExecutor.sol";

/// @title ValdoraExecutorStorageLib
/// @notice ERC-7201 namespaced storage library for the address of the ValdoraExecutor of a PlasmaVault
/// @dev Runs in PlasmaVault's delegatecall context. The executor is created once and its address is never changed:
///      the library has no function that sets the address from outside.
/// @author IPOR Labs
library ValdoraExecutorStorageLib {
    /// @notice Emitted when the ValdoraExecutor of a PlasmaVault is created
    /// @param executor Address of the created executor
    /// @param plasmaVault Address of the PlasmaVault that controls the executor
    event ValdoraExecutorCreated(address executor, address plasmaVault);

    /// @dev keccak256(abi.encode(uint256(keccak256("io.ipor.valdora.Executor")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VALDORA_EXECUTOR_SLOT = 0x321fc3f8036b7d47ea1a54e296646e2a2e9f00b587552c031a3bc8732fb09b00;

    /// @custom:storage-location erc7201:io.ipor.valdora.Executor
    struct ValdoraExecutorStorage {
        /// @dev Address of the ValdoraExecutor, address(0) until it is created
        address executor;
    }

    /// @notice Gets the ValdoraExecutor address
    /// @return executorAddress Address of the executor, or address(0) if it has not been created yet
    function getExecutor() internal view returns (address executorAddress) {
        executorAddress = _getStorage().executor;
    }

    /// @notice Gets the ValdoraExecutor address, creating the executor on the first call
    /// @dev The constructor of ValdoraExecutor rejects a zero PlasmaVault address.
    /// @param plasmaVault_ Address of the PlasmaVault that controls the executor
    /// @return executorAddress Address of the executor
    function getOrCreateExecutor(address plasmaVault_) internal returns (address executorAddress) {
        ValdoraExecutorStorage storage $ = _getStorage();
        executorAddress = $.executor;

        if (executorAddress == address(0)) {
            executorAddress = address(new ValdoraExecutor(plasmaVault_));
            $.executor = executorAddress;
            emit ValdoraExecutorCreated(executorAddress, plasmaVault_);
        }
    }

    function _getStorage() private pure returns (ValdoraExecutorStorage storage $) {
        assembly {
            $.slot := VALDORA_EXECUTOR_SLOT
        }
    }
}
