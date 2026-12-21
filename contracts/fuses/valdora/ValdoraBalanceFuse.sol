// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {IMarketBalanceFuse} from "../IMarketBalanceFuse.sol";
import {IValdoraVault} from "./ext/IValdoraVault.sol";
import {ValdoraExecutorStorageLib} from "./lib/ValdoraExecutorStorageLib.sol";
import {ValdoraPendingRequestsStorageLib} from "./lib/ValdoraPendingRequestsStorageLib.sol";
import {ValdoraRequestLib} from "./lib/ValdoraRequestLib.sol";
import {IporMath} from "../../libraries/math/IporMath.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../libraries/PlasmaVaultLib.sol";
import {IPriceOracleMiddleware} from "../../price_oracle/IPriceOracleMiddleware.sol";
import {Errors} from "../../libraries/errors/Errors.sol";

/// @title ValdoraBalanceFuse
/// @notice Balance fuse of the Valdora market: reports the value of the Valdora position held by the ValdoraExecutor
///         of the PlasmaVault, in USD with 18 decimals
/// @dev Substrates are the granted Valdora vault addresses. The whole position lives on the executor, so the
///      PlasmaVault itself holds nothing of this market. For every substrate the value in the Valdora asset is:
///      - the executor's Valdora shares converted with `assetForShares` (not called when the share balance is zero);
///      - plus the recorded `assetAmount` of every tracked request that is still open (Pending), classified by
///        ValdoraRequestLib; a tracked record that is neither open nor closed reverts with the library's named error,
///        which is not caught, so the market refresh reverts instead of returning a silently wrong value;
///      - plus the executor's balance of the asset (redemption payouts not claimed yet), counted once per asset even
///        when several substrates share it.
///      Amounts are summed per asset and each non-zero amount is priced through the price oracle middleware of the
///      PlasmaVault; a missing oracle or a zero price reverts. A zero amount does not query the price, but the amount
///      is not under the control of the PlasmaVault: anyone can send 1 wei of the asset, or one share of the granted
///      Valdora vault, to the public executor address, and the next refresh then asks for the price of that asset. So
///      the asset of every granted Valdora vault needs a price source before the vault is granted; otherwise a
///      donation makes the refresh of the market revert until a price source is added or the substrate is revoked.
///      The code does not ignore a non-zero amount of an unpriced asset, because that would undervalue the position.
///      If `asset()` of a Valdora vault changes, the fuse reads the balance of the new asset: it can return a lower
///      value (zero when only a payout in the old asset is held) without reverting.
///      The function is a view and writes nothing: pruning of closed requests is done by the action fuses.
/// @author IPOR Labs
contract ValdoraBalanceFuse is IMarketBalanceFuse {
    /// @notice Thrown when the PlasmaVault has no price oracle middleware and a non-zero amount must be priced
    error ValdoraBalanceFusePriceOracleNotSet();

    /// @notice Thrown when the price oracle middleware returns a zero price for an asset with a non-zero amount
    /// @param asset Address of the asset
    error ValdoraBalanceFuseAssetPriceIsZero(address asset);

    /// @notice Address of this fuse contract version
    address public immutable VERSION;

    /// @notice Market id whose substrates are the granted Valdora vault addresses
    uint256 public immutable MARKET_ID;

    /// @notice Initializes the fuse with the Valdora market id
    /// @param marketId_ Market id of the Valdora market (must not be zero)
    constructor(uint256 marketId_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Calculates the value of the Valdora position of the PlasmaVault in USD (18 decimals)
    /// @dev Returns zero when the market has no substrates or the executor has not been created yet.
    /// @return balanceValue Value of the position in USD, normalized to 18 decimals
    function balanceOf() external view override returns (uint256 balanceValue) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);
        uint256 substratesLength = substrates.length;
        if (substratesLength == 0) {
            return 0;
        }

        address executor = ValdoraExecutorStorageLib.getExecutor();
        if (executor == address(0)) {
            return 0;
        }

        address[] memory assets = new address[](substratesLength);
        uint256[] memory amounts = new uint256[](substratesLength);
        uint256 assetsCount;

        address valdoraVault;
        address asset;
        uint256 assetIndex;
        for (uint256 i; i < substratesLength; ++i) {
            valdoraVault = PlasmaVaultConfigLib.bytes32ToAddress(substrates[i]);
            asset = IValdoraVault(valdoraVault).asset();

            assetIndex = _indexOf(assets, assetsCount, asset);
            if (assetIndex == assetsCount) {
                assets[assetsCount] = asset;
                // Unclaimed payouts on the executor, counted once per asset
                amounts[assetsCount] = IERC20(asset).balanceOf(executor);
                ++assetsCount;
            }

            amounts[assetIndex] += _positionAssetAmount(valdoraVault, executor);
        }

        address priceOracleMiddleware = PlasmaVaultLib.getPriceOracleMiddleware();
        uint256 price;
        uint256 priceDecimals;
        for (uint256 i; i < assetsCount; ++i) {
            if (amounts[i] == 0) {
                continue;
            }
            if (priceOracleMiddleware == address(0)) {
                revert ValdoraBalanceFusePriceOracleNotSet();
            }
            asset = assets[i];
            (price, priceDecimals) = IPriceOracleMiddleware(priceOracleMiddleware).getAssetPrice(asset);
            if (price == 0) {
                revert ValdoraBalanceFuseAssetPriceIsZero(asset);
            }
            balanceValue += IporMath.convertToWad(amounts[i] * price, IERC20Metadata(asset).decimals() + priceDecimals);
        }
    }

    /// @dev Value of the executor's shares plus the recorded amounts of its open tracked requests, in the asset of the
    ///      Valdora vault. Errors of ValdoraRequestLib propagate.
    function _positionAssetAmount(address valdoraVault_, address executor_) private view returns (uint256 amount) {
        uint256 shares = IERC20(valdoraVault_).balanceOf(executor_);
        if (shares > 0) {
            amount = IValdoraVault(valdoraVault_).assetForShares(shares);
        }

        uint64[] memory requestIds = ValdoraPendingRequestsStorageLib.getRequestIds(valdoraVault_);
        uint256 idsLength = requestIds.length;
        bool isOpen;
        uint256 requestAssetAmount;
        for (uint256 j; j < idsLength; ++j) {
            (isOpen, requestAssetAmount) = ValdoraRequestLib.getOpenAssetAmount(
                valdoraVault_,
                requestIds[j],
                executor_
            );
            if (isOpen) {
                amount += requestAssetAmount;
            }
        }
    }

    /// @dev Index of `asset_` among the first `count_` entries of `assets_`, or `count_` when it is not there
    function _indexOf(address[] memory assets_, uint256 count_, address asset_) private pure returns (uint256) {
        for (uint256 k; k < count_; ++k) {
            if (assets_[k] == asset_) {
                return k;
            }
        }
        return count_;
    }
}
