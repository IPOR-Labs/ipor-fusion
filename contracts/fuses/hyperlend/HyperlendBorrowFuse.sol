// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {IHyperCorePendingSafeFuse} from "../../interfaces/IHyperCorePendingSafeFuse.sol";
import {IHyperlendPool} from "./ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "./ext/IHyperlendPoolAddressesProvider.sol";
import {HyperlendPositionLib} from "./lib/HyperlendPositionLib.sol";

/// @notice Structure for entering (borrow) to the Hyperlend protocol
struct HyperlendBorrowFuseEnterData {
    /// @notice asset address to borrow
    address asset;
    /// @notice asset amount to borrow
    uint256 amount;
}

/// @notice Structure for exiting (repay) from the Hyperlend protocol
struct HyperlendBorrowFuseExitData {
    /// @notice borrowed asset address to repay
    address asset;
    /// @notice borrowed asset amount to repay (type(uint256).max repays the whole debt at execution time)
    uint256 amount;
}

/// @title Fuse Hyperlend Borrow protocol responsible for borrowing and repaying assets in variable interest rate on the Hyperlend protocol based on preconfigured market substrates
/// @notice Fuse for Hyperlend protocol responsible for borrowing and repaying assets, enforcing an LTV cap after every borrow
/// @dev Substrates in this fuse are the assets that are used in the Hyperlend protocol for a given MARKET_ID
/// @dev Every borrow is followed by `HyperlendPositionLib.checkLtvCap`; repay is never blocked
/// @author IPOR Labs
contract HyperlendBorrowFuse is IFuseCommon, IHyperCorePendingSafeFuse {
    using SafeERC20 for ERC20;

    /// @notice interest rate mode = 2 in Hyperlend means variable interest rate.
    uint256 public constant INTEREST_RATE_MODE = 2;

    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;
    /// @notice The address of the Hyperlend Pool Addresses Provider
    address public immutable HYPERLEND_POOL_ADDRESSES_PROVIDER;
    /// @notice Global maximum LTV (1e18 = 100%) enforced after every borrow
    uint256 public immutable MAX_LTV;

    /// @notice Emitted when entering the Hyperlend borrow fuse
    /// @param version The address of the fuse version
    /// @param asset The address of the asset borrowed
    /// @param amount The amount of the asset borrowed
    /// @param interestRateMode The interest rate mode (2 for variable)
    event HyperlendBorrowFuseEnter(address version, address asset, uint256 amount, uint256 interestRateMode);

    /// @notice Emitted when exiting the Hyperlend borrow fuse (repay)
    /// @param version The address of the fuse version
    /// @param asset The address of the asset repaid
    /// @param repaidAmount The amount of the asset repaid
    /// @param interestRateMode The interest rate mode (2 for variable)
    event HyperlendBorrowFuseExit(address version, address asset, uint256 repaidAmount, uint256 interestRateMode);

    /// @notice Error thrown when an unsupported asset is used in enter or exit operations
    /// @param action The action being performed ("enter" or "exit")
    /// @param asset The address of the unsupported asset
    error HyperlendBorrowFuseUnsupportedAsset(string action, address asset);

    /// @notice Constructor for HyperlendBorrowFuse
    /// @param marketId_ The Market ID associated with the Fuse
    /// @param poolAddressesProvider_ The address of the Hyperlend Pool Addresses Provider
    /// @param maxLtv_ Global maximum LTV (1e18 = 100%), must be in (0, 1e18]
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
    /// @dev Answers `true` only for `exit` (repay). Repaying lowers the debt of the vault and cannot open or increase
    ///      exposure. Every other selector answers `false`: `enter` borrows, which adds debt and moves borrowed funds
    ///      out of the pool (it shares its selector with `HyperlendSupplyFuse.enter`, which is why the answer comes
    ///      from the fuse code and not from the selector alone), and `enterTransient` and `exitTransient` are not
    ///      entry functions of a forwarded action.
    function isHyperCorePendingSafe(bytes4 selector_) external pure override returns (bool) {
        return selector_ == this.exit.selector;
    }

    /// @notice Enters (borrows) assets from Hyperlend protocol and enforces the LTV cap
    /// @param data_ Enter data containing asset address and amount to borrow
    /// @return asset The address of the borrowed asset
    /// @return amount The amount of assets borrowed
    function enter(HyperlendBorrowFuseEnterData memory data_) public returns (address asset, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, 0);
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.asset)) {
            revert HyperlendBorrowFuseUnsupportedAsset("enter", data_.asset);
        }

        IHyperlendPool(IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPool()).borrow(
            data_.asset,
            data_.amount,
            INTEREST_RATE_MODE,
            0,
            address(this)
        );

        HyperlendPositionLib.checkLtvCap(MARKET_ID, HYPERLEND_POOL_ADDRESSES_PROVIDER, MAX_LTV);

        emit HyperlendBorrowFuseEnter(VERSION, data_.asset, data_.amount, INTEREST_RATE_MODE);

        return (data_.asset, data_.amount);
    }

    /// @notice Enters (borrows) assets from Hyperlend protocol using transient storage for inputs
    /// @dev Reads asset and amount from transient storage
    /// @dev Writes returned asset and amount to transient storage outputs
    function enterTransient() external {
        bytes32 assetBytes32 = TransientStorageLib.getInput(VERSION, 0);
        bytes32 amountBytes32 = TransientStorageLib.getInput(VERSION, 1);

        address asset = PlasmaVaultConfigLib.bytes32ToAddress(assetBytes32);
        uint256 amount = TypeConversionLib.toUint256(amountBytes32);

        HyperlendBorrowFuseEnterData memory data = HyperlendBorrowFuseEnterData({asset: asset, amount: amount});

        (address returnedAsset, uint256 returnedAmount) = enter(data);

        bytes32[] memory outputs = new bytes32[](2);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedAmount);

        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Exits (repays) assets to Hyperlend protocol
    /// @dev The pool allowance is reset to zero after the repay, so no open allowance is left when the pool
    /// pulls less than approved (type(uint256).max or overpayment).
    /// @dev In a HyperCore Core->EVM bridge window the record settles when the vault balance of the bridged token
    /// reaches the balance at send plus the bridged amount. A plain repay lowers the existing balance below that
    /// threshold, so it can delay settlement until the timeout (and a supply of the token does the same); repaying with
    /// aTokens (`HyperlendRepayWithATokensFuse`) does not move the underlying and has no such delay.
    /// @param data_ Exit data containing asset address and amount to repay
    /// @return asset The address of the repaid asset
    /// @return amount The amount of assets repaid
    function exit(HyperlendBorrowFuseExitData memory data_) public returns (address asset, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, 0);
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.asset)) {
            revert HyperlendBorrowFuseUnsupportedAsset("exit", data_.asset);
        }

        address pool = IHyperlendPoolAddressesProvider(HYPERLEND_POOL_ADDRESSES_PROVIDER).getPool();

        ERC20(data_.asset).forceApprove(pool, data_.amount);

        uint256 repaidAmount = IHyperlendPool(pool).repay(data_.asset, data_.amount, INTEREST_RATE_MODE, address(this));

        ERC20(data_.asset).forceApprove(pool, 0);

        emit HyperlendBorrowFuseExit(VERSION, data_.asset, repaidAmount, INTEREST_RATE_MODE);

        return (data_.asset, repaidAmount);
    }

    /// @notice Exits (repays) assets to Hyperlend protocol using transient storage for inputs
    /// @dev Reads asset and amount from transient storage
    /// @dev Writes returned asset and amount to transient storage outputs
    function exitTransient() external {
        bytes32 assetBytes32 = TransientStorageLib.getInput(VERSION, 0);
        bytes32 amountBytes32 = TransientStorageLib.getInput(VERSION, 1);

        address asset = PlasmaVaultConfigLib.bytes32ToAddress(assetBytes32);
        uint256 amount = TypeConversionLib.toUint256(amountBytes32);

        HyperlendBorrowFuseExitData memory data = HyperlendBorrowFuseExitData({asset: asset, amount: amount});

        (address returnedAsset, uint256 returnedAmount) = exit(data);

        bytes32[] memory outputs = new bytes32[](2);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedAmount);

        TransientStorageLib.setOutputs(VERSION, outputs);
    }
}
