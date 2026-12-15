// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IPriceOracleMiddleware} from "../../../../contracts/price_oracle/IPriceOracleMiddleware.sol";

/// @title ListaLendingPriceOracleMiddlewareMock
/// @notice Price oracle middleware stand-in for the balance fuse unit tests: a settable price per asset and a global
///         revert switch. Like the real middleware, an asset without a price source reverts with `UnsupportedAsset`
///         and a zero price reverts with `UnexpectedPriceResult`.
contract ListaLendingPriceOracleMiddlewareMock {
    /// @notice Raised by `getAssetPrice` while the revert switch is on
    error ListaLendingPriceOracleMiddlewareMockReverted();

    struct AssetPrice {
        bool supported;
        uint256 price;
        uint256 decimals;
    }

    mapping(address => AssetPrice) private _prices;

    /// @notice When true, every `getAssetPrice` call reverts
    bool public reverts;

    function setAssetPrice(address asset_, uint256 price_, uint256 decimals_) external {
        _prices[asset_] = AssetPrice({supported: true, price: price_, decimals: decimals_});
    }

    function removeAssetPrice(address asset_) external {
        delete _prices[asset_];
    }

    function setReverts(bool reverts_) external {
        reverts = reverts_;
    }

    function getAssetPrice(address asset_) external view returns (uint256 assetPrice, uint256 decimals) {
        if (reverts) {
            revert ListaLendingPriceOracleMiddlewareMockReverted();
        }
        AssetPrice memory entry = _prices[asset_];
        if (!entry.supported) {
            revert IPriceOracleMiddleware.UnsupportedAsset();
        }
        if (entry.price == 0) {
            revert IPriceOracleMiddleware.UnexpectedPriceResult();
        }
        return (entry.price, entry.decimals);
    }
}
