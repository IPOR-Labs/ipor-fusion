// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IFuseCommon} from "../IFuse.sol";
import {MErc20} from "./ext/MErc20.sol";
import {MComptroller} from "./ext/MComptroller.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultStorageLib} from "../../libraries/PlasmaVaultStorageLib.sol";
import {MoonwellHelperLib} from "./MoonwellHelperLib.sol";
import {MoonwellPositionLib} from "./MoonwellPositionLib.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";

/// @notice Data structure for borrowing assets from Moonwell
/// @dev This structure contains the asset address and amount to borrow from Moonwell markets
struct MoonwellBorrowFuseEnterData {
    /// @notice The address of the underlying asset to borrow
    address asset;
    /// @notice The amount of underlying asset to borrow (in asset decimals)
    uint256 amount;
}

/// @notice Data structure for repaying borrowed assets to Moonwell
/// @dev This structure contains the asset address and amount to repay to Moonwell markets
struct MoonwellBorrowFuseExitData {
    /// @notice The address of the borrowed asset to repay
    address asset;
    /// @notice The amount of borrowed asset to repay (in asset decimals)
    uint256 amount;
}

/// @title MoonwellBorrowFuse
/// @notice Fuse for borrowing and repaying assets in the Moonwell protocol
/// @dev Handles borrowing assets from Moonwell markets and repaying borrowed positions
/// @dev Every borrow is checked by `MoonwellPositionLib` (IL-9860): at the end of the `PlasmaVault.execute` when the
///      balance fuse of the market supports it, right after the borrow otherwise. A repay is never blocked, so an
///      account below the minimum health factor can always be repaired through `exit`
/// @dev A borrow from the mToken that is the vault's own underlying asset, or while the vault is a member of that
///      market, is refused (see `enter`)
contract MoonwellBorrowFuse is IFuseCommon {
    using SafeERC20 for IERC20;

    /// @notice Version of this contract for tracking
    address public immutable VERSION;

    /// @notice Market ID this fuse is associated with
    uint256 public immutable MARKET_ID;

    /// @notice Comptroller of the venue (account liquidity read for the health factor)
    address public immutable COMPTROLLER;

    /// @notice Minimum health factor of the vault account in WAD (1e18 = the venue limit only), see MoonwellPositionLib
    uint256 public immutable MIN_HEALTH_FACTOR;

    event MoonwellBorrowEntered(address version, address asset, address market, uint256 amount);
    event MoonwellBorrowExited(address version, address asset, address market, uint256 amount);

    /// @notice Thrown when the asset has no mToken among the market substrates (borrow and repay paths)
    /// @param asset The underlying asset that is not supported
    error MoonwellBorrowFuseUnsupportedAsset(address asset);
    error MoonwellBorrowFuseBorrowFailed();

    /// @notice A borrow from the mToken that is the vault's own underlying asset is refused
    /// @param mToken The mToken that is the vault underlying
    error MoonwellBorrowFuseVaultUnderlyingMToken(address mToken);

    /// @notice A borrow is refused while the vault is a member of the market of its own underlying mToken
    /// @param vaultUnderlying The vault underlying asset, an mToken the vault has entered as collateral
    error MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral(address vaultUnderlying);

    /// @notice The mToken of the borrowed asset belongs to another comptroller than the one of the fuse
    /// @param mToken The market of the borrowed asset
    /// @param mTokenComptroller The comptroller the mToken reports
    /// @param comptroller The comptroller of the fuse
    error MoonwellBorrowFuseMTokenOfAnotherComptroller(address mToken, address mTokenComptroller, address comptroller);
    error MoonwellBorrowFuseRepayFailed();

    /// @param marketId_ Market id (21 Moonwell on Base, 64 Venus core pool); zero reverts `MoonwellInvalidMarketId`
    /// @param comptroller_ Comptroller of the venue; zero, without code or with a zero `oracle()` reverts
    ///        `MoonwellInvalidComptroller`
    /// @param minHealthFactor_ Minimum health factor of the vault account in WAD, from 1e18 to 10e18, otherwise reverts
    ///        `MoonwellInvalidMinHealthFactor` (see MoonwellPositionLib). Use the same value in the supply and
    ///        enable market fuses of the market.
    constructor(uint256 marketId_, address comptroller_, uint256 minHealthFactor_) {
        MoonwellPositionLib.validateMarketId(marketId_);
        MoonwellPositionLib.validateComptroller(comptroller_);
        MoonwellPositionLib.validateMinHealthFactor(minHealthFactor_);
        VERSION = address(this);
        MARKET_ID = marketId_;
        COMPTROLLER = comptroller_;
        MIN_HEALTH_FACTOR = minHealthFactor_;
    }

    /**
     * @notice Borrows assets from Moonwell protocol
     * @param data_ Struct containing the asset address and amount to borrow
     * @return asset The address of the borrowed asset
     * @return market The address of the mToken (market) where the asset was borrowed
     * @return amount The amount of assets borrowed (in asset decimals)
     * @dev This function:
     *      1. Validates that the amount is non-zero (returns early if zero)
     *      2. Retrieves the mToken address for the given asset from market substrates
     *      3. Reverts when the mToken belongs to another comptroller, is the vault underlying or the vault is a
     *         member of the market of its underlying mToken
     *      4. Calls the mToken's borrow function to borrow the specified amount
     *      5. Reverts if the borrow operation fails (non-zero error code)
     *      6. Applies the health factor rule of `MoonwellPositionLib` around the borrow (deferred to the end of the
     *         execute when possible)
     *      7. Emits an event with the borrow details including the mToken address
     */
    function enter(
        MoonwellBorrowFuseEnterData memory data_
    ) public returns (address asset, address market, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, address(0), 0);
        }

        MErc20 mToken = MErc20(_getMToken(data_.asset));
        market = address(mToken);
        asset = data_.asset;
        amount = data_.amount;

        address mTokenComptroller = MErc20(market).comptroller();
        if (mTokenComptroller != COMPTROLLER) {
            revert MoonwellBorrowFuseMTokenOfAnotherComptroller(market, mTokenComptroller, COMPTROLLER);
        }

        /// @dev A borrow enters the borrowed market, which would turn the vault's idle mTokens into collateral. The
        ///      balance fuse does not count them in this market (IL-9739), so a debt against them would be hidden by
        ///      its zero floor. See also MoonwellEnableMarketFuse.enter.
        address vaultUnderlying = PlasmaVaultStorageLib.getERC4626Storage().asset;
        if (market == vaultUnderlying) {
            revert MoonwellBorrowFuseVaultUnderlyingMToken(market);
        }

        /// @dev A vault that is already a member of the market of its underlying mToken would count those idle mTokens
        ///      as collateral behind the new debt, which the balance fuse does not value in this market
        if (MComptroller(COMPTROLLER).checkMembership(address(this), vaultUnderlying)) {
            revert MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral(vaultUnderlying);
        }

        (MoonwellPositionLib.Position memory positionBefore, bool deferred) = MoonwellPositionLib
            .beforeHealthLoweringAction(MARKET_ID, COMPTROLLER, MIN_HEALTH_FACTOR, false);

        if (mToken.borrow(amount) != 0) {
            revert MoonwellBorrowFuseBorrowFailed();
        }

        MoonwellPositionLib.afterHealthLoweringAction(positionBefore, deferred, COMPTROLLER, MIN_HEALTH_FACTOR);

        emit MoonwellBorrowEntered(VERSION, asset, market, amount);
    }

    /**
     * @notice Repays borrowed assets to Moonwell protocol
     * @param data_ Struct containing the asset address and amount to repay
     * @return asset The address of the repaid asset
     * @return market The address of the mToken (market) where the asset was repaid
     * @return amount The amount of assets repaid (in asset decimals)
     * @dev This function:
     *      1. Validates that the amount is non-zero (returns early if zero)
     *      2. Retrieves the mToken address for the given asset from market substrates
     *      3. Approves the mToken to spend the repayment amount
     *      4. Calls the mToken's repayBorrow function to repay the specified amount
     *      5. Reverts if the repay operation fails (non-zero error code)
     *      6. Revokes the approval after repayment
     *      7. Emits an event with the repay details including the mToken address
     */
    function exit(
        MoonwellBorrowFuseExitData memory data_
    ) public returns (address asset, address market, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, address(0), 0);
        }

        MErc20 mToken = MErc20(_getMToken(data_.asset));
        market = address(mToken);
        asset = data_.asset;
        amount = data_.amount;

        IERC20(asset).forceApprove(market, amount);

        if (mToken.repayBorrow(amount) != 0) {
            revert MoonwellBorrowFuseRepayFailed();
        }

        IERC20(asset).forceApprove(market, 0);

        emit MoonwellBorrowExited(VERSION, asset, market, amount);
    }

    /// @dev Resolves the mToken of the asset from the market substrates, reverting with the borrow fuse error
    function _getMToken(address asset_) private view returns (address mToken) {
        mToken = MoonwellHelperLib.findMToken(PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID), asset_);
        if (mToken == address(0)) {
            revert MoonwellBorrowFuseUnsupportedAsset(asset_);
        }
    }

    /**
     * @notice Enters (borrows) assets from Moonwell using transient storage for parameters
     * @dev Reads asset and amount from transient storage inputs.
     *      Input 0: asset address (bytes32)
     *      Input 1: amount (bytes32)
     *      Writes returned asset, market, and amount to transient storage outputs.
     */
    function enterTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        address asset = TypeConversionLib.toAddress(inputs[0]);
        uint256 amount = TypeConversionLib.toUint256(inputs[1]);

        (address returnedAsset, address returnedMarket, uint256 returnedAmount) = enter(
            MoonwellBorrowFuseEnterData(asset, amount)
        );

        bytes32[] memory outputs = new bytes32[](3);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedMarket);
        outputs[2] = TypeConversionLib.toBytes32(returnedAmount);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /**
     * @notice Exits (repays) assets to Moonwell using transient storage for parameters
     * @dev Reads asset and amount from transient storage inputs.
     *      Input 0: asset address (bytes32)
     *      Input 1: amount (bytes32)
     *      Writes returned asset, market, and amount to transient storage outputs.
     */
    function exitTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        address asset = TypeConversionLib.toAddress(inputs[0]);
        uint256 amount = TypeConversionLib.toUint256(inputs[1]);

        (address returnedAsset, address returnedMarket, uint256 returnedAmount) = exit(
            MoonwellBorrowFuseExitData(asset, amount)
        );

        bytes32[] memory outputs = new bytes32[](3);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedMarket);
        outputs[2] = TypeConversionLib.toBytes32(returnedAmount);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }
}
