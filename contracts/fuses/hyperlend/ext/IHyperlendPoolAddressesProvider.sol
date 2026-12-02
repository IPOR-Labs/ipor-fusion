// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

/// @title IHyperlendPoolAddressesProvider
/// @notice Trimmed interface of the Hyperlend PoolAddressesProvider
interface IHyperlendPoolAddressesProvider {
    /// @notice Returns the address of the Hyperlend pool
    function getPool() external view returns (address);

    /// @notice Returns the address of the Hyperlend pool data provider
    function getPoolDataProvider() external view returns (address);
}
