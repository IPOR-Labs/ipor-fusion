// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IPriceOracleMiddleware} from "contracts/price_oracle/IPriceOracleMiddleware.sol";

/// @title ValdoraPriceOracleMock
/// @notice Price oracle middleware double: an asset without a configured price reverts, like the real middleware
///         does for an asset without a price source. Only getAssetPrice is implemented.
contract ValdoraPriceOracleMock is IPriceOracleMiddleware {
    error ValdoraPriceOracleMockUnknownAsset(address asset);
    error ValdoraPriceOracleMockNotImplemented();

    struct Price {
        bool isSet;
        uint256 price;
        uint256 decimals;
    }

    mapping(address asset => Price price) private _prices;

    function setPrice(address asset_, uint256 price_, uint256 decimals_) external {
        _prices[asset_] = Price({isSet: true, price: price_, decimals: decimals_});
    }

    function getAssetPrice(address asset_) external view override returns (uint256 assetPrice, uint256 decimals) {
        Price memory p = _prices[asset_];
        if (!p.isSet) {
            revert ValdoraPriceOracleMockUnknownAsset(asset_);
        }
        return (p.price, p.decimals);
    }

    function getAssetsPrices(address[] calldata) external pure override returns (uint256[] memory, uint256[] memory) {
        revert ValdoraPriceOracleMockNotImplemented();
    }

    function getSourceOfAssetPrice(address) external pure override returns (address) {
        revert ValdoraPriceOracleMockNotImplemented();
    }

    function setAssetsPricesSources(address[] calldata, address[] calldata) external pure override {
        revert ValdoraPriceOracleMockNotImplemented();
    }

    function QUOTE_CURRENCY() external pure override returns (address) {
        return address(0);
    }

    function QUOTE_CURRENCY_DECIMALS() external pure override returns (uint256) {
        return 8;
    }
}
