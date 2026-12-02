// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IHyperlendPoolAddressesProvider} from "../../../../contracts/fuses/hyperlend/ext/IHyperlendPoolAddressesProvider.sol";

/// @title HyperlendPoolAddressesProviderMock
/// @notice Hyperlend PoolAddressesProvider for unit tests: returns the configured pool and pool data provider.
contract HyperlendPoolAddressesProviderMock is IHyperlendPoolAddressesProvider {
    address private _pool;
    address private _poolDataProvider;

    constructor(address pool_, address poolDataProvider_) {
        _pool = pool_;
        _poolDataProvider = poolDataProvider_;
    }

    /// @inheritdoc IHyperlendPoolAddressesProvider
    function getPool() external view returns (address) {
        return _pool;
    }

    /// @inheritdoc IHyperlendPoolAddressesProvider
    function getPoolDataProvider() external view returns (address) {
        return _poolDataProvider;
    }
}
