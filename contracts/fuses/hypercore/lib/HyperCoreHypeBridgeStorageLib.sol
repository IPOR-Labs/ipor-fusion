// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title HyperCoreHypeBridgeStorageLib
/// @notice Stores the address of the HYPE bridge adapter of a vault in an isolated ERC-7201 slot of the vault storage.
/// @dev The adapter address is written once by `HyperCoreHypeBridgeCreateFuse` and read by `HyperCoreHypeBridgeFuse`;
///      both run by delegatecall, so the slot is in the vault storage, and the address is never taken from calldata.
library HyperCoreHypeBridgeStorageLib {
    /// @dev Storage slot of the adapter address.
    /// @dev Calculation: keccak256(abi.encode(uint256(keccak256("io.ipor.hypercore.HypeBridgeAdapter")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant HYPE_BRIDGE_ADAPTER_SLOT =
        0x5f7e6436e07acdcd2dc8d34cc28c3ece6f14dff189bcb815fff03f55af8b0000;

    /// @custom:storage-location erc7201:io.ipor.hypercore.HypeBridgeAdapter
    struct HypeBridgeAdapterStorage {
        /// @dev Address of the HYPE bridge adapter of the vault, zero when it was not created yet
        address adapter;
    }

    /// @notice Sets the HYPE bridge adapter address
    /// @param adapter_ Address of the adapter
    function setHypeBridgeAdapter(address adapter_) internal {
        _getHypeBridgeAdapterStorage().adapter = adapter_;
    }

    /// @notice Gets the HYPE bridge adapter address
    /// @return Address of the adapter, zero when it was not created yet
    function getHypeBridgeAdapter() internal view returns (address) {
        return _getHypeBridgeAdapterStorage().adapter;
    }

    function _getHypeBridgeAdapterStorage() private pure returns (HypeBridgeAdapterStorage storage storagePtr) {
        assembly {
            storagePtr.slot := HYPE_BRIDGE_ADAPTER_SLOT
        }
    }
}
