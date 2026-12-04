// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20Metadata} from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceOracleMiddleware} from "../../../price_oracle/IPriceOracleMiddleware.sol";
import {Errors} from "../../../libraries/errors/Errors.sol";
import {IporMath} from "../../../libraries/math/IporMath.sol";
import {PlasmaVaultConfigLib} from "../../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../libraries/PlasmaVaultLib.sol";
import {IHyperlendPoolAddressesProvider} from "../ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperlendPoolDataProvider} from "../ext/IHyperlendPoolDataProvider.sol";
import {HyperlendSubstrateLib} from "./HyperlendSubstrateLib.sol";

/// @title HyperlendPositionLib
/// @author IPOR Labs
/// @notice Reads the position of the Plasma Vault in the Hyperlend core pool in USD and checks the LTV cap.
/// @dev One definition of the position, shared by the LTV cap of the capped fuses and by the balance fuse:
///      - C (collateral) = aToken balances of granted assets whose `usageAsCollateralEnabled` flag is set;
///      - F (free supply) = aToken balances of granted assets without the flag;
///      - D (debt) = stable plus variable debt of granted assets (stable debt is always 0 on Hyperlend).
///      Only Asset words of the market are read (`HyperlendSubstrateLib.isAssetSubstrate`); MaxLtv words, the zero
///      word, unknown tags and dirty address words are skipped. Every granted asset costs exactly one
///      `getUserReserveData(asset, address(this))` call on the pool data provider, and the substrate list is loaded
///      once per call of this library.
///      Values are USD in WAD, priced with the PriceOracleMiddleware of the Plasma Vault. Supply values are rounded
///      down (`IporMath.convertToWad`) and debt values rounded up (`Math.ceilDiv`), per asset, so rounding always
///      works against the borrower and never overstates the vault.
///      Accepted side effects (documented in the README):
///      - a position on an asset whose grant was removed is invisible to both the valuation and the cap (grant
///        changes are not validated against open positions);
///      - collateral enabled on a reserve with liquidation threshold 0 is counted as C.
///      All functions are `internal` (inlined into the calling fuse, no linked library) and must run in the context
///      of the Plasma Vault (delegatecall), because the position is read for `address(this)` and the substrates and
///      the price oracle middleware are read from the vault storage.
library HyperlendPositionLib {
    /// @dev 1.0 in WAD; LTV values and USD values are WAD.
    uint256 private constant WAD = 1e18;

    /// @dev Decimals of the WAD-normalized USD values.
    uint256 private constant WAD_DECIMALS = 18;

    /// @notice The position after the operation exceeds the effective LTV cap: `debtUsd * 1e18 > maxLtv * collateralUsd`.
    /// @param debtUsd Debt of the vault in USD (WAD, each asset rounded up).
    /// @param collateralUsd Supply enabled as collateral in USD (WAD, each asset rounded down).
    /// @param maxLtv Effective cap in WAD: `min(globalMaxLtv, lowest canonical MaxLtv substrate)`.
    error HyperlendLtvCapExceeded(uint256 debtUsd, uint256 collateralUsd, uint256 maxLtv);

    /// @notice Returns the position of the vault in USD: collateral C, free supply F and debt D.
    /// @dev A price is read only for an asset with a supply or a debt; an empty substrate list returns zeros without
    ///      any external call. Never negative by construction; the caller applies its own netting (the balance fuse
    ///      values the market at `F + max(0, C - D)`).
    /// @param marketId_ Market id whose Asset substrates are read (63 for Hyperlend).
    /// @param poolAddressesProvider_ Hyperlend PoolAddressesProvider (source of the pool data provider).
    /// @return collateralUsd Supply with the collateral flag in USD (WAD, each asset rounded down).
    /// @return freeSupplyUsd Supply without the collateral flag in USD (WAD, each asset rounded down).
    /// @return debtUsd Stable plus variable debt in USD (WAD, each asset rounded up).
    /// @custom:revert Errors.UnsupportedQuoteCurrencyFromOracle When the oracle returns price 0 for an asset with a
    ///                position.
    function getPositionUsd(
        uint256 marketId_,
        address poolAddressesProvider_
    ) internal view returns (uint256 collateralUsd, uint256 freeSupplyUsd, uint256 debtUsd) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(marketId_);
        if (substrates.length == 0) {
            return (0, 0, 0);
        }

        address dataProvider = IHyperlendPoolAddressesProvider(poolAddressesProvider_).getPoolDataProvider();
        address priceOracleMiddleware = PlasmaVaultLib.getPriceOracleMiddleware();

        uint256 supplyValue;
        uint256 debtValue;
        bool usageAsCollateral;

        for (uint256 i; i < substrates.length; ++i) {
            if (!HyperlendSubstrateLib.isAssetSubstrate(substrates[i])) {
                continue;
            }

            (supplyValue, debtValue, usageAsCollateral) = _getAssetPositionUsd(
                dataProvider,
                priceOracleMiddleware,
                HyperlendSubstrateLib.substrateToAsset(substrates[i])
            );

            if (usageAsCollateral) {
                collateralUsd += supplyValue;
            } else {
                freeSupplyUsd += supplyValue;
            }
            debtUsd += debtValue;
        }
    }

    /// @notice Reverts when the current position of the vault exceeds the effective LTV cap.
    /// @dev Called by the capped fuses after the operation (borrow, withdrawal of a collateral-flagged supply incl.
    ///      instant withdraw, disabling collateral). Reverts when `D * 1e18 > maxLtv * C`; equality passes; `C == 0`
    ///      with `D > 0` always reverts.
    ///      Order of work:
    ///      1. one `getUserReserveData` per granted asset; when the debt in asset units is 0 on every asset, returns
    ///         without reading any price and without reading the MaxLtv words (with no debt the LTV is 0 and cannot be
    ///         above any cap);
    ///      2. the effective cap `HyperlendSubstrateLib.getEffectiveMaxLtv` (reverts on a malformed MaxLtv word);
    ///      3. a price is read only for an asset with a debt or with a collateral-flagged supply; supply without the
    ///         flag never enters C, so an asset holding only free supply never needs a price here.
    ///      The comparison uses multiplication, so the check adds no rounding of its own. `globalMaxLtv_` must be at
    ///      most 1e18 (the fuse constructors enforce it), which keeps `maxLtv * C` far from overflow.
    /// @param marketId_ Market id whose substrates are read (63 for Hyperlend).
    /// @param poolAddressesProvider_ Hyperlend PoolAddressesProvider (source of the pool data provider).
    /// @param globalMaxLtv_ Global cap of the fuse in WAD (constructor immutable `MAX_LTV`).
    /// @custom:revert HyperlendLtvCapExceeded When `D * 1e18 > maxLtv * C`.
    /// @custom:revert HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate When the vault has debt and a MaxLtv word
    ///                carries non-zero reserved bits.
    /// @custom:revert Errors.UnsupportedQuoteCurrencyFromOracle When the oracle returns price 0 for an asset with a
    ///                debt or with a collateral-flagged supply.
    function checkLtvCap(uint256 marketId_, address poolAddressesProvider_, uint256 globalMaxLtv_) internal view {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(marketId_);
        if (substrates.length == 0) {
            return;
        }

        (uint256[] memory collateralAmounts, uint256[] memory debtAmounts, bool hasDebt) = _readCapAmounts(
            substrates,
            IHyperlendPoolAddressesProvider(poolAddressesProvider_).getPoolDataProvider()
        );

        if (!hasDebt) {
            return;
        }

        uint256 maxLtv = HyperlendSubstrateLib.getEffectiveMaxLtv(substrates, globalMaxLtv_);

        (uint256 collateralUsd, uint256 debtUsd) = _sumCapValuesUsd(
            substrates,
            collateralAmounts,
            debtAmounts,
            PlasmaVaultLib.getPriceOracleMiddleware()
        );

        if (debtUsd * WAD > maxLtv * collateralUsd) {
            revert HyperlendLtvCapExceeded(debtUsd, collateralUsd, maxLtv);
        }
    }

    /// @notice Reads, with one data-provider call per granted asset, the amounts the cap check needs.
    /// @dev Amounts are kept per substrate index in asset units, so the second pass prices only what it needs.
    ///      Non-Asset words keep zeros in both arrays.
    /// @param substrates_ Market substrates loaded once by the caller.
    /// @param dataProvider_ Hyperlend pool data provider.
    /// @return collateralAmounts Supply of each asset with the collateral flag (0 without the flag).
    /// @return debtAmounts Stable plus variable debt of each asset.
    /// @return hasDebt True when any granted asset has debt.
    function _readCapAmounts(
        bytes32[] memory substrates_,
        address dataProvider_
    ) private view returns (uint256[] memory collateralAmounts, uint256[] memory debtAmounts, bool hasDebt) {
        uint256 length = substrates_.length;
        collateralAmounts = new uint256[](length);
        debtAmounts = new uint256[](length);

        uint256 supplyAmount;
        uint256 debtAmount;
        bool usageAsCollateral;

        for (uint256 i; i < length; ++i) {
            if (!HyperlendSubstrateLib.isAssetSubstrate(substrates_[i])) {
                continue;
            }

            (supplyAmount, debtAmount, usageAsCollateral) = _readReserve(
                dataProvider_,
                HyperlendSubstrateLib.substrateToAsset(substrates_[i])
            );

            if (usageAsCollateral) {
                collateralAmounts[i] = supplyAmount;
            }
            if (debtAmount > 0) {
                debtAmounts[i] = debtAmount;
                hasDebt = true;
            }
        }
    }

    /// @notice Prices the amounts read by `_readCapAmounts`: C (rounded down) and D (rounded up) in USD.
    /// @dev Reads a price only for an index with a collateral-flagged supply or a debt.
    /// @param substrates_ Market substrates loaded once by the caller.
    /// @param collateralAmounts_ Collateral-flagged supply per substrate index, in asset units.
    /// @param debtAmounts_ Debt per substrate index, in asset units.
    /// @param priceOracleMiddleware_ Price oracle middleware of the vault.
    /// @return collateralUsd C in USD (WAD).
    /// @return debtUsd D in USD (WAD).
    function _sumCapValuesUsd(
        bytes32[] memory substrates_,
        uint256[] memory collateralAmounts_,
        uint256[] memory debtAmounts_,
        address priceOracleMiddleware_
    ) private view returns (uint256 collateralUsd, uint256 debtUsd) {
        uint256 length = substrates_.length;
        uint256 collateralValue;
        uint256 debtValue;

        for (uint256 i; i < length; ++i) {
            if (collateralAmounts_[i] == 0 && debtAmounts_[i] == 0) {
                continue;
            }

            (collateralValue, debtValue) = _convertToUsd(
                priceOracleMiddleware_,
                HyperlendSubstrateLib.substrateToAsset(substrates_[i]),
                collateralAmounts_[i],
                debtAmounts_[i]
            );

            collateralUsd += collateralValue;
            debtUsd += debtValue;
        }
    }

    /// @notice Values the position of the vault on one asset (one data-provider call, at most one price read).
    /// @dev No price is read when the asset has neither supply nor debt.
    /// @param dataProvider_ Hyperlend pool data provider.
    /// @param priceOracleMiddleware_ Price oracle middleware of the vault.
    /// @param asset_ Underlying asset of the reserve.
    /// @return supplyValue Supply in USD (WAD, rounded down).
    /// @return debtValue Debt in USD (WAD, rounded up).
    /// @return usageAsCollateral True when the supply of the reserve is enabled as collateral.
    function _getAssetPositionUsd(
        address dataProvider_,
        address priceOracleMiddleware_,
        address asset_
    ) private view returns (uint256 supplyValue, uint256 debtValue, bool usageAsCollateral) {
        uint256 supplyAmount;
        uint256 debtAmount;
        (supplyAmount, debtAmount, usageAsCollateral) = _readReserve(dataProvider_, asset_);
        if (supplyAmount == 0 && debtAmount == 0) {
            return (0, 0, usageAsCollateral);
        }
        (supplyValue, debtValue) = _convertToUsd(priceOracleMiddleware_, asset_, supplyAmount, debtAmount);
    }

    /// @notice Reads the reserve position of the vault for one asset (one data-provider call).
    /// @param dataProvider_ Hyperlend pool data provider.
    /// @param asset_ Underlying asset of the reserve.
    /// @return supplyAmount aToken balance in asset units.
    /// @return debtAmount Stable plus variable debt in asset units.
    /// @return usageAsCollateral True when the supply of the reserve is enabled as collateral.
    function _readReserve(
        address dataProvider_,
        address asset_
    ) private view returns (uint256 supplyAmount, uint256 debtAmount, bool usageAsCollateral) {
        uint256 stableDebt;
        uint256 variableDebt;
        (supplyAmount, stableDebt, variableDebt, , , , , , usageAsCollateral) = IHyperlendPoolDataProvider(
            dataProvider_
        ).getUserReserveData(asset_, address(this));
        debtAmount = stableDebt + variableDebt;
    }

    /// @notice Converts a supply amount and a debt amount of one asset to USD in WAD.
    /// @dev Reads one price; the supply value is rounded down and the debt value rounded up.
    /// @param priceOracleMiddleware_ Price oracle middleware of the vault.
    /// @param asset_ Asset to price.
    /// @param supplyAmount_ Supply in asset units.
    /// @param debtAmount_ Debt in asset units.
    /// @return supplyValue Supply in USD (WAD, rounded down).
    /// @return debtValue Debt in USD (WAD, rounded up).
    /// @custom:revert Errors.UnsupportedQuoteCurrencyFromOracle When the oracle returns price 0.
    function _convertToUsd(
        address priceOracleMiddleware_,
        address asset_,
        uint256 supplyAmount_,
        uint256 debtAmount_
    ) private view returns (uint256 supplyValue, uint256 debtValue) {
        (uint256 price, uint256 priceDecimals) = IPriceOracleMiddleware(priceOracleMiddleware_).getAssetPrice(asset_);
        if (price == 0) {
            revert Errors.UnsupportedQuoteCurrencyFromOracle();
        }

        uint256 valueDecimals = IERC20Metadata(asset_).decimals() + priceDecimals;

        supplyValue = IporMath.convertToWad(supplyAmount_ * price, valueDecimals);
        debtValue = _convertToWadRoundUp(debtAmount_ * price, valueDecimals);
    }

    /// @notice Converts a value with `decimals_` decimals to WAD, rounding up when decimals are dropped.
    /// @param value_ Value to convert.
    /// @param decimals_ Decimals of the value.
    /// @return Value in WAD.
    function _convertToWadRoundUp(uint256 value_, uint256 decimals_) private pure returns (uint256) {
        if (decimals_ > WAD_DECIMALS) {
            return Math.ceilDiv(value_, 10 ** (decimals_ - WAD_DECIMALS));
        }
        return value_ * 10 ** (WAD_DECIMALS - decimals_);
    }
}
