// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Errors} from "../../libraries/errors/Errors.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {IHyperlendPool} from "./ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "./ext/IHyperlendPoolAddressesProvider.sol";
import {HyperlendPositionLib} from "./lib/HyperlendPositionLib.sol";

/// @title HyperlendCollateralFuse
/// @notice Fuse for Hyperlend responsible for enabling and disabling an asset as collateral
/// @dev Enabling (enter) is never blocked by the LTV cap. Disabling (exit) always checks the LTV cap afterwards,
/// even when the collateral flag of the asset was already off; the pool's own behaviour for no-op cases
/// (disable with zero balance or flag already off is a silent no-op, enable with zero balance reverts) is not pre-checked.
/// @author IPOR Labs
contract HyperlendCollateralFuse is IFuseCommon {
    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;
    /// @notice The address of the Hyperlend Pool Addresses Provider
    address public immutable HYPERLEND_POOL_ADDRESSES_PROVIDER;
    /// @notice Global maximum LTV (debt / collateral, 1e18 = 100%) enforced after disabling collateral
    uint256 public immutable MAX_LTV;

    /// @notice Error thrown when the asset is not granted as a substrate of the market
    /// @param action The action being performed (enter/exit)
    /// @param asset The address of the asset
    error HyperlendCollateralFuseUnsupportedAsset(string action, address asset);

    /// @notice Emitted when an asset is enabled as collateral on Hyperlend
    /// @param version The address of the fuse version
    /// @param asset The address of the collateral asset
    event HyperlendCollateralFuseEnter(address version, address asset);

    /// @notice Emitted when an asset is disabled as collateral on Hyperlend
    /// @param version The address of the fuse version
    /// @param asset The address of the collateral asset
    event HyperlendCollateralFuseExit(address version, address asset);

    /// @notice Constructor for HyperlendCollateralFuse
    /// @param marketId_ The Market ID associated with the Fuse
    /// @param poolAddressesProvider_ The address of the Hyperlend Pool Addresses Provider
    /// @param maxLtv_ The global maximum LTV (1e18 = 100%), must be in (0, 1e18]
    constructor(uint256 marketId_, address poolAddressesProvider_, uint256 maxLtv_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (poolAddressesProvider_ == address(0)) {
            revert Errors.WrongAddress();
        }
        if (maxLtv_ == 0 || maxLtv_ > 1e18) {
            revert Errors.WrongValue();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        HYPERLEND_POOL_ADDRESSES_PROVIDER = poolAddressesProvider_;
        MAX_LTV = maxLtv_;
    }

    /// @notice Enables the asset as collateral on Hyperlend
    /// @dev Never blocked by the LTV cap. Reverts in the pool when the vault holds no aToken of the asset.
    /// @param assetAddress_ The address of the collateral asset to enable
    function enter(address assetAddress_) public {
        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, assetAddress_)) {
            revert HyperlendCollateralFuseUnsupportedAsset("enter", assetAddress_);
        }

        IHyperlendPool(IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPool())
            .setUserUseReserveAsCollateral(assetAddress_, true);

        emit HyperlendCollateralFuseEnter(VERSION, assetAddress_);
    }

    /// @notice Enables the asset as collateral using transient storage for inputs
    /// @dev Reads asset from transient storage at index 0 and writes it back to outputs
    function enterTransient() external {
        address asset = TypeConversionLib.toAddress(TransientStorageLib.getInput(VERSION, 0));

        enter(asset);

        bytes32[] memory outputs = new bytes32[](1);
        outputs[0] = TypeConversionLib.toBytes32(asset);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Disables the asset as collateral on Hyperlend and then checks the LTV cap
    /// @dev The cap is always checked after the disable, including when the flag was already off.
    /// Reverts with HyperlendPositionLib.HyperlendLtvCapExceeded when the resulting LTV is above the cap.
    /// @param assetAddress_ The address of the collateral asset to disable
    function exit(address assetAddress_) public {
        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, assetAddress_)) {
            revert HyperlendCollateralFuseUnsupportedAsset("exit", assetAddress_);
        }

        IHyperlendPool(IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPool())
            .setUserUseReserveAsCollateral(assetAddress_, false);

        HyperlendPositionLib.checkLtvCap(MARKET_ID, HYPERLEND_POOL_ADDRESSES_PROVIDER, MAX_LTV);

        emit HyperlendCollateralFuseExit(VERSION, assetAddress_);
    }

    /// @notice Disables the asset as collateral using transient storage for inputs
    /// @dev Reads asset from transient storage at index 0 and writes it back to outputs
    function exitTransient() external {
        address asset = TypeConversionLib.toAddress(TransientStorageLib.getInput(VERSION, 0));

        exit(asset);

        bytes32[] memory outputs = new bytes32[](1);
        outputs[0] = TypeConversionLib.toBytes32(asset);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }
}
