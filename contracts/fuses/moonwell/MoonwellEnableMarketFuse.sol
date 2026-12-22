// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuse.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultStorageLib} from "../../libraries/PlasmaVaultStorageLib.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";
import {MComptroller} from "./ext/MComptroller.sol";
import {MoonwellPositionLib} from "./MoonwellPositionLib.sol";

/// @notice Data for enabling markets as collateral in Moonwell
/// @param mTokens Array of mToken addresses to enable as collateral
struct MoonwellEnableMarketFuseEnterData {
    address[] mTokens;
}

/// @notice Data for disabling markets as collateral in Moonwell
/// @param mTokens Array of mToken addresses to disable as collateral
struct MoonwellEnableMarketFuseExitData {
    address[] mTokens;
}

/// @title MoonwellEnableMarketFuse
/// @notice Fuse for enabling and disabling markets(mTokens) as collateral in the Moonwell protocol
/// @dev Manages which markets can be used as collateral for borrowing
contract MoonwellEnableMarketFuse is IFuseCommon {
    /// @notice Version of this contract for tracking
    address public immutable VERSION;

    /// @notice Market ID this fuse is associated with
    uint256 public immutable MARKET_ID;

    /// @notice Moonwell Comptroller contract reference
    MComptroller public immutable COMPTROLLER;

    /// @notice Minimum health factor of the vault account in WAD (1e18 = the venue limit only), checked after a
    ///         disable of collateral (IL-9860)
    uint256 public immutable MIN_HEALTH_FACTOR;

    /// @notice Emitted when markets (mTokens) are successfully enabled as collateral in Moonwell
    /// @param version The address of this fuse contract version
    /// @param mTokens Array of mToken addresses that were successfully enabled as collateral
    event MoonwellMarketEnabled(address version, address[] mTokens);

    /// @notice Emitted when a market (mToken) is successfully disabled as collateral in Moonwell
    /// @param version The address of this fuse contract version
    /// @param mToken The mToken address that was successfully disabled as collateral
    event MoonwellMarketDisabled(address version, address mToken);

    error MoonwellEnableMarketFuseUnsupportedMToken(address mToken);
    error MoonwellEnableMarketFuseEmptyArray();

    /// @notice The mToken that is the vault's own underlying asset cannot be enabled as collateral
    /// @param mToken The mToken that is the vault underlying
    error MoonwellEnableMarketFuseVaultUnderlyingMToken(address mToken);

    /// @notice The Comptroller returned a non-zero error code from `enterMarkets` for an mToken
    /// @param mToken The first mToken of the batch whose code was non-zero
    /// @param code The vendor error code returned by the Comptroller
    error MoonwellEnableMarketFuseEnterMarketFailed(address mToken, uint256 code);

    /// @notice The Comptroller returned a non-zero error code from `exitMarket` for an mToken
    /// @param mToken The mToken that could not be disabled as collateral (e.g. it backs an outstanding debt)
    /// @param code The vendor error code returned by the Comptroller
    error MoonwellEnableMarketFuseExitMarketFailed(address mToken, uint256 code);

    /// @param marketId_ Market id (21 Moonwell on Base, 64 Venus core pool); zero reverts `MoonwellInvalidMarketId`
    /// @param comptroller_ Comptroller of the venue; zero, without code or with a zero `oracle()` reverts
    ///        `MoonwellInvalidComptroller`
    /// @param minHealthFactor_ Minimum health factor of the vault account in WAD, from 1e18 to 10e18, otherwise reverts
    ///        `MoonwellInvalidMinHealthFactor` (see MoonwellPositionLib). Use the same value in the supply and
    ///        borrow fuses of the market.
    constructor(uint256 marketId_, address comptroller_, uint256 minHealthFactor_) {
        MoonwellPositionLib.validateMarketId(marketId_);
        MoonwellPositionLib.validateComptroller(comptroller_);
        MoonwellPositionLib.validateMinHealthFactor(minHealthFactor_);
        VERSION = address(this);
        MARKET_ID = marketId_;
        COMPTROLLER = MComptroller(comptroller_);
        MIN_HEALTH_FACTOR = minHealthFactor_;
    }

    /// @notice Enable markets as collateral in Moonwell
    /// @dev All or nothing: if the Comptroller returns a non-zero code for any mToken, the whole call reverts with
    ///      `MoonwellEnableMarketFuseEnterMarketFailed` (also through `enterTransient`).
    /// @param data_ Struct containing array of mToken addresses to enable
    /// @return mTokens Array of mToken addresses that were enabled
    function enter(MoonwellEnableMarketFuseEnterData memory data_) public returns (address[] memory mTokens) {
        uint256 len = data_.mTokens.length;
        if (len == 0) {
            revert MoonwellEnableMarketFuseEmptyArray();
        }

        bytes32[] memory assetsRaw = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);

        /// @dev The vault's idle mTokens of its own underlying asset must never become collateral: the balance fuse
        ///      does not count them in this market (IL-9739), so a debt against them would be hidden by its zero floor
        ///      and the NAV overstated. A disable (`exit`) of that mToken stays allowed.
        address vaultUnderlying = PlasmaVaultStorageLib.getERC4626Storage().asset;

        // Validate all mTokens
        for (uint256 i; i < len; ++i) {
            if (!_isSupportedMToken(assetsRaw, data_.mTokens[i])) {
                revert MoonwellEnableMarketFuseUnsupportedMToken(data_.mTokens[i]);
            }
            if (data_.mTokens[i] == vaultUnderlying) {
                revert MoonwellEnableMarketFuseVaultUnderlyingMToken(data_.mTokens[i]);
            }
        }

        // Enter the markets
        uint256[] memory errors = COMPTROLLER.enterMarkets(data_.mTokens);

        // Any non-zero code reverts the whole batch (all or nothing); the first failing mToken is reported
        for (uint256 i; i < len; ++i) {
            if (errors[i] != 0) {
                revert MoonwellEnableMarketFuseEnterMarketFailed(data_.mTokens[i], errors[i]);
            }
        }

        mTokens = data_.mTokens;
        emit MoonwellMarketEnabled(VERSION, mTokens);
    }

    /// @notice Disable markets as collateral in Moonwell
    /// @dev All or nothing: if the Comptroller refuses any mToken, the whole call reverts with
    ///      `MoonwellEnableMarketFuseExitMarketFailed`, so earlier mTokens of the batch stay enabled
    ///      (also through `exitTransient`).
    /// @param data_ Struct containing array of mToken addresses to disable
    /// @return mTokens Array of mToken addresses that were processed
    function exit(MoonwellEnableMarketFuseExitData memory data_) public returns (address[] memory mTokens) {
        uint256 len = data_.mTokens.length;

        if (len == 0) {
            revert MoonwellEnableMarketFuseEmptyArray();
        }

        bytes32[] memory assetsRaw = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);
        mTokens = data_.mTokens;

        (MoonwellPositionLib.Position memory before, bool deferred) = MoonwellPositionLib.beforeHealthLoweringAction(
            MARKET_ID,
            address(COMPTROLLER),
            MIN_HEALTH_FACTOR,
            false
        );

        // Exit each market individually
        for (uint256 i; i < len; ++i) {
            address mToken = mTokens[i];

            if (!_isSupportedMToken(assetsRaw, mToken)) {
                revert MoonwellEnableMarketFuseUnsupportedMToken(mToken);
            }

            uint256 error = COMPTROLLER.exitMarket(mToken);

            if (error != 0) {
                revert MoonwellEnableMarketFuseExitMarketFailed(mToken, error);
            }

            emit MoonwellMarketDisabled(VERSION, mToken);
        }

        /// @dev A disabled collateral leaves the account liquidity; checked once after the whole batch (or at the end of
        ///      the execute). It reverts only when the account ends below the minimum and lower than before, so a
        ///      disable that does not change the health factor (an empty or not entered market, zero-weight
        ///      collateral) passes even when the account is already below the minimum.
        MoonwellPositionLib.afterHealthLoweringAction(before, deferred, address(COMPTROLLER), MIN_HEALTH_FACTOR);
    }

    /// @dev Checks if an mToken is supported for the given market ID
    /// @param assetsRaw_ array of substrate addresses
    /// @param mToken_ mToken address to validate
    /// @return bool True if mToken is supported, false otherwise
    function _isSupportedMToken(bytes32[] memory assetsRaw_, address mToken_) internal view returns (bool) {
        uint256 len = assetsRaw_.length;
        if (len == 0) {
            return false;
        }
        for (uint256 i; i < len; ++i) {
            if (PlasmaVaultConfigLib.bytes32ToAddress(assetsRaw_[i]) == mToken_) {
                return true;
            }
        }
        return false;
    }

    /// @notice Enters the Fuse using transient storage for parameters
    /// @dev Reads mTokens array from transient storage.
    ///      Input 0: mTokensLength (uint256)
    ///      Inputs 1 to mTokensLength: mTokens (address[])
    ///      Writes returned mTokens array length and elements to transient storage outputs.
    function enterTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        uint256 mTokensLength = TypeConversionLib.toUint256(inputs[0]);

        address[] memory mTokens = new address[](mTokensLength);
        for (uint256 i; i < mTokensLength; ++i) {
            mTokens[i] = TypeConversionLib.toAddress(inputs[1 + i]);
        }

        address[] memory returnedMTokens = enter(MoonwellEnableMarketFuseEnterData(mTokens));

        bytes32[] memory outputs = new bytes32[](1 + returnedMTokens.length);
        outputs[0] = TypeConversionLib.toBytes32(returnedMTokens.length);
        for (uint256 i; i < returnedMTokens.length; ++i) {
            outputs[1 + i] = TypeConversionLib.toBytes32(returnedMTokens[i]);
        }
        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Exits the Fuse using transient storage for parameters
    /// @dev Reads mTokens array from transient storage.
    ///      Input 0: mTokensLength (uint256)
    ///      Inputs 1 to mTokensLength: mTokens (address[])
    ///      Writes returned mTokens array length and elements to transient storage outputs.
    function exitTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        uint256 mTokensLength = TypeConversionLib.toUint256(inputs[0]);

        address[] memory mTokens = new address[](mTokensLength);
        for (uint256 i; i < mTokensLength; ++i) {
            mTokens[i] = TypeConversionLib.toAddress(inputs[1 + i]);
        }

        address[] memory returnedMTokens = exit(MoonwellEnableMarketFuseExitData(mTokens));

        bytes32[] memory outputs = new bytes32[](1 + returnedMTokens.length);
        outputs[0] = TypeConversionLib.toBytes32(returnedMTokens.length);
        for (uint256 i; i < returnedMTokens.length; ++i) {
            outputs[1 + i] = TypeConversionLib.toBytes32(returnedMTokens[i]);
        }
        TransientStorageLib.setOutputs(VERSION, outputs);
    }
}
