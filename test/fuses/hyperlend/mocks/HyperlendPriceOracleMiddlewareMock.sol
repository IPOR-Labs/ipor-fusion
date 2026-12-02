// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IPriceOracleMiddleware} from "../../../../contracts/price_oracle/IPriceOracleMiddleware.sol";

/// @title HyperlendPriceOracleMiddlewareMock
/// @notice Price oracle middleware for unit tests with a "revert on price read" switch.
/// @dev `revertAll` makes every `getAssetPrice` revert; `revertForAsset` does it for one asset only. A test that
///      passes with the switch on proves that the code path read no price (of that asset).
contract HyperlendPriceOracleMiddlewareMock is IPriceOracleMiddleware {
    /// @notice Raised by `getAssetPrice` while a revert switch covers the asset.
    error HyperlendPriceOracleMiddlewareMockPriceRead(address asset);

    /// @notice When true, every `getAssetPrice` reverts.
    bool public revertAll;

    /// @notice When true for an asset, `getAssetPrice` of that asset reverts.
    mapping(address asset => bool) public revertForAsset;

    mapping(address asset => uint256) private _prices;
    mapping(address asset => uint256) private _decimals;

    /// @notice Sets the price of `asset_` with `decimals_` decimals (0 is a valid price for the tests).
    function setPrice(address asset_, uint256 price_, uint256 decimals_) external {
        _prices[asset_] = price_;
        _decimals[asset_] = decimals_;
    }

    /// @notice Switches the global revert on or off.
    function setRevertAll(bool revertAll_) external {
        revertAll = revertAll_;
    }

    /// @notice Switches the revert for one asset on or off.
    function setRevertForAsset(address asset_, bool revert_) external {
        revertForAsset[asset_] = revert_;
    }

    /// @inheritdoc IPriceOracleMiddleware
    function getAssetPrice(address asset) public view returns (uint256 assetPrice, uint256 decimals) {
        if (revertAll || revertForAsset[asset]) {
            revert HyperlendPriceOracleMiddlewareMockPriceRead(asset);
        }
        return (_prices[asset], _decimals[asset]);
    }

    /// @inheritdoc IPriceOracleMiddleware
    function getAssetsPrices(
        address[] calldata assets
    ) external view returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        uint256 length = assets.length;
        assetPrices = new uint256[](length);
        decimalsList = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            (assetPrices[i], decimalsList[i]) = getAssetPrice(assets[i]);
        }
    }

    /// @inheritdoc IPriceOracleMiddleware
    function getSourceOfAssetPrice(address) external pure returns (address) {
        return address(0);
    }

    /// @inheritdoc IPriceOracleMiddleware
    function setAssetsPricesSources(address[] calldata, address[] calldata) external pure {}

    /// @inheritdoc IPriceOracleMiddleware
    //solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY() external pure returns (address) {
        return address(0);
    }

    /// @inheritdoc IPriceOracleMiddleware
    //solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY_DECIMALS() external pure returns (uint256) {
        return 18;
    }
}
