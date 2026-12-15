// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {IporMath} from "../../libraries/math/IporMath.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {IFuseInstantWithdraw} from "../IFuseInstantWithdraw.sol";
import {IHyperCorePendingSafeFuse} from "../../interfaces/IHyperCorePendingSafeFuse.sol";
import {IHyperlendPool} from "./ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "./ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperlendPoolDataProvider} from "./ext/IHyperlendPoolDataProvider.sol";
import {HyperlendPositionLib} from "./lib/HyperlendPositionLib.sol";

/// @dev Struct for entering with supply to the Hyperlend protocol
struct HyperlendSupplyFuseEnterData {
    /// @notice asset address to supply
    address asset;
    /// @notice asset amount to supply
    uint256 amount;
}

/// @dev Struct for exiting with supply (withdraw) from the Hyperlend protocol
struct HyperlendSupplyFuseExitData {
    /// @notice asset address to withdraw
    address asset;
    /// @notice asset amount to withdraw
    uint256 amount;
}

/// @title HyperlendSupplyFuse
/// @notice Fuse for the Hyperlend protocol responsible for supplying and withdrawing assets, with the LTV cap
///         checked after a withdrawal of an asset that was used as collateral
/// @dev Supply is never blocked by the cap. A withdrawal checks the cap only when the collateral flag of the asset
///      was on before the withdrawal; withdrawing a deposit without the flag changes neither collateral nor debt.
/// @author IPOR Labs
contract HyperlendSupplyFuse is IFuseCommon, IFuseInstantWithdraw, IHyperCorePendingSafeFuse {
    using SafeERC20 for ERC20;

    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;
    /// @notice The address of the Hyperlend Pool Addresses Provider
    address public immutable HYPERLEND_POOL_ADDRESSES_PROVIDER;
    /// @notice Global LTV cap of the fuse in WAD (1e18 = 100%)
    uint256 public immutable MAX_LTV;

    /// @notice Emitted when entering the Hyperlend supply fuse
    /// @param version The address of the fuse version
    /// @param asset The address of the asset supplied
    /// @param amount The amount of the asset supplied
    event HyperlendSupplyFuseEnter(address version, address asset, uint256 amount);

    /// @notice Emitted when exiting the Hyperlend supply fuse
    /// @param version The address of the fuse version
    /// @param asset The address of the asset withdrawn
    /// @param amount The amount of the asset withdrawn
    event HyperlendSupplyFuseExit(address version, address asset, uint256 amount);

    /// @notice Emitted when the withdrawal in the instant withdraw path fails
    /// @param version The address of the fuse version
    /// @param asset The address of the asset withdrawn
    /// @param amount The amount of the asset requested from the pool
    event HyperlendSupplyFuseExitFailed(address version, address asset, uint256 amount);

    /// @notice Thrown when the asset is not supported by the fuse
    /// @param action The action being performed (enter/exit)
    /// @param asset The address of the asset
    error HyperlendSupplyFuseUnsupportedAsset(string action, address asset);

    /// @notice Constructor for HyperlendSupplyFuse
    /// @param marketId_ The Market ID associated with the Fuse
    /// @param poolAddressesProvider_ The address of the Hyperlend Pool Addresses Provider
    /// @param maxLtv_ Global LTV cap in WAD, must be in (0, 1e18]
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

    /// @inheritdoc IHyperCorePendingSafeFuse
    /// @dev Answers `true` only for `enter` (supply). Supplying adds collateral and cannot raise debt, so a top-up of
    ///      an existing buffer improves the health of a position that is already open while a HyperCore transfer is
    ///      pending. A first supply from a zero balance creates the aToken position, and Hyperlend turns the collateral
    ///      flag on by itself, which cannot be undone through the entry contract in the window (the collateral fuse has
    ///      no marker). In a HyperCore to EVM bridge window a supply of the bridged token moves the underlying out of
    ///      the vault, so, like a plain repay, it delays settlement until the timeout. Every other selector answers `false`: `exit` and
    ///      `instantWithdraw` remove collateral, and `enterTransient` and `exitTransient` are not entry functions of
    ///      a forwarded action. Note that `HyperlendBorrowFuse.enter` shares the selector of this `enter`, which is why
    ///      the answer comes from the fuse code and not from the selector alone.
    function isHyperCorePendingSafe(bytes4 selector_) external pure override returns (bool) {
        return selector_ == this.enter.selector;
    }

    /// @notice Enters (supplies) assets to the Hyperlend protocol
    /// @dev The amount is clipped to the vault balance of the asset. Never checks the LTV cap.
    /// @param data_ Enter data containing asset address and amount to supply
    /// @return asset The address of the supplied asset
    /// @return amount The amount of assets supplied
    function enter(HyperlendSupplyFuseEnterData memory data_) public returns (address asset, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, data_.amount);
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.asset)) {
            revert HyperlendSupplyFuseUnsupportedAsset("enter", data_.asset);
        }

        uint256 finalAmount = IporMath.min(ERC20(data_.asset).balanceOf(address(this)), data_.amount);

        if (finalAmount == 0) {
            return (data_.asset, 0);
        }

        IHyperlendPool pool = _pool();

        ERC20(data_.asset).forceApprove(address(pool), finalAmount);

        pool.supply(data_.asset, finalAmount, address(this), 0);

        emit HyperlendSupplyFuseEnter(VERSION, data_.asset, finalAmount);

        return (data_.asset, finalAmount);
    }

    /// @notice Enters (supplies) assets to the Hyperlend protocol using transient storage for inputs
    /// @dev Reads asset and amount from transient storage, writes returned asset and amount to transient outputs
    function enterTransient() external {
        address asset = PlasmaVaultConfigLib.bytes32ToAddress(TransientStorageLib.getInput(VERSION, 0));
        uint256 amount = TypeConversionLib.toUint256(TransientStorageLib.getInput(VERSION, 1));

        (address returnedAsset, uint256 returnedAmount) = enter(HyperlendSupplyFuseEnterData(asset, amount));

        bytes32[] memory outputs = new bytes32[](2);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedAmount);

        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Exits (withdraws) assets from the Hyperlend protocol
    /// @dev Reverts with HyperlendPositionLib.HyperlendLtvCapExceeded when the asset was used as collateral and the
    ///      withdrawal leaves the position above the LTV cap
    /// @param data_ Exit data containing asset address and amount to withdraw
    /// @return asset The address of the withdrawn asset
    /// @return amount The amount of assets withdrawn
    function exit(HyperlendSupplyFuseExitData calldata data_) public returns (address asset, uint256 amount) {
        return _exit(data_, false);
    }

    /// @notice Exits (withdraws) assets from the Hyperlend protocol using transient storage for inputs
    /// @dev Reads asset and amount from transient storage, writes returned asset and amount to transient outputs
    function exitTransient() external {
        address asset = PlasmaVaultConfigLib.bytes32ToAddress(TransientStorageLib.getInput(VERSION, 0));
        uint256 amount = TypeConversionLib.toUint256(TransientStorageLib.getInput(VERSION, 1));

        (address returnedAsset, uint256 returnedAmount) = _exit(HyperlendSupplyFuseExitData(asset, amount), false);

        bytes32[] memory outputs = new bytes32[](2);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedAmount);

        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Performs instant withdrawal from the Hyperlend protocol
    /// @dev The pool withdrawal is wrapped in try/catch; the LTV cap check is outside of it and reverts normally.
    ///      The amount is clipped to the aToken balance and to the free liquidity of the reserve.
    /// @param params_ Array of parameters: params[0] - amount in underlying asset, params[1] - asset address
    function instantWithdraw(bytes32[] calldata params_) external override {
        uint256 amount = uint256(params_[0]);

        address asset = PlasmaVaultConfigLib.bytes32ToAddress(params_[1]);

        _exit(HyperlendSupplyFuseExitData(asset, amount), true);
    }

    /// @notice Internal function to exit (withdraw) assets from the Hyperlend protocol
    /// @param data_ Exit data containing asset address and amount to withdraw
    /// @param instant_ True on the instant withdraw path (liquidity clip and try/catch around the pool call)
    /// @return asset The address of the withdrawn asset
    /// @return amount The amount of assets withdrawn, 0 when a caught instant withdrawal failed
    function _exit(
        HyperlendSupplyFuseExitData memory data_,
        bool instant_
    ) internal returns (address asset, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, data_.amount);
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.asset)) {
            revert HyperlendSupplyFuseUnsupportedAsset("exit", data_.asset);
        }

        /// @dev Collateral flag and aToken balance are read BEFORE the withdrawal: a full withdrawal clears the flag.
        (uint256 aTokenBalance, bool wasCollateral) = _readSupply(data_.asset);

        uint256 finalAmount = IporMath.min(aTokenBalance, data_.amount);

        /// @dev Instant withdraw path only: the pool pays a withdrawal in full or not at all, so cap the request at
        ///      the free liquidity of the reserve. The ALPHA exit stays uncapped (above the liquidity it reverts).
        if (instant_ && finalAmount > 0) {
            finalAmount = IporMath.min(finalAmount, _availableLiquidity(data_.asset));
        }

        if (finalAmount == 0) {
            return (data_.asset, 0);
        }

        bool withdrawn;
        (amount, withdrawn) = _performWithdraw(data_.asset, finalAmount, instant_);

        /// @dev Outside any try/catch: an exceeded cap reverts with error data. Nothing to check when the withdrawal
        ///      failed (state unchanged) or when the asset was not collateral (neither C nor D changed).
        if (withdrawn && wasCollateral) {
            HyperlendPositionLib.checkLtvCap(MARKET_ID, HYPERLEND_POOL_ADDRESSES_PROVIDER, MAX_LTV);
        }

        return (data_.asset, amount);
    }

    /// @notice Reads the aToken balance and the collateral flag of the vault in a reserve
    /// @param asset_ The address of the underlying asset of the reserve
    /// @return aTokenBalance The aToken balance of the vault
    /// @return collateralEnabled True when the asset is used as collateral by the vault
    function _readSupply(address asset_) private view returns (uint256 aTokenBalance, bool collateralEnabled) {
        (aTokenBalance, , , , , , , , collateralEnabled) = IHyperlendPoolDataProvider(
            IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPoolDataProvider()
        ).getUserReserveData(asset_, address(this));
    }

    /// @notice Free liquidity of the reserve: the underlying held by the aToken or the virtual underlying balance
    ///         of the pool, whichever is lower
    /// @param asset_ The address of the underlying asset of the reserve
    /// @return liquidity The amount of the underlying asset the pool can pay out now
    function _availableLiquidity(address asset_) private view returns (uint256 liquidity) {
        (address aToken, , ) = IHyperlendPoolDataProvider(
            IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPoolDataProvider()
        ).getReserveTokensAddresses(asset_);

        liquidity = IporMath.min(ERC20(asset_).balanceOf(aToken), _pool().getVirtualUnderlyingBalance(asset_));
    }

    /// @notice Performs the actual withdrawal from the Hyperlend protocol
    /// @param asset_ The address of the asset to withdraw
    /// @param finalAmount_ The amount to withdraw
    /// @param catchExceptions_ Whether to catch exceptions of the pool call
    /// @return amount The amount withdrawn by the pool, 0 when the pool call failed and was caught
    /// @return withdrawn False only when the pool call failed and was caught
    function _performWithdraw(
        address asset_,
        uint256 finalAmount_,
        bool catchExceptions_
    ) private returns (uint256 amount, bool withdrawn) {
        IHyperlendPool pool = _pool();

        if (catchExceptions_) {
            try pool.withdraw(asset_, finalAmount_, address(this)) returns (uint256 withdrawnAmount) {
                emit HyperlendSupplyFuseExit(VERSION, asset_, withdrawnAmount);
                return (withdrawnAmount, true);
            } catch {
                /// @dev if withdraw failed, continue with the next step
                emit HyperlendSupplyFuseExitFailed(VERSION, asset_, finalAmount_);
                return (0, false);
            }
        }

        uint256 result = pool.withdraw(asset_, finalAmount_, address(this));
        emit HyperlendSupplyFuseExit(VERSION, asset_, result);
        return (result, true);
    }

    /// @notice Current Hyperlend pool
    /// @return The pool resolved through the pool addresses provider
    function _pool() private view returns (IHyperlendPool) {
        return IHyperlendPool(IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPool());
    }
}
