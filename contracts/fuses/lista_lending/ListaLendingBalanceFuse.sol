// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IMorpho, MarketParams, Id, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";
import {SharesMathLib} from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";

import {IMarketBalanceFuse} from "../IMarketBalanceFuse.sol";
import {IPriceOracleMiddleware} from "../../price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../libraries/PlasmaVaultLib.sol";
import {IporMath} from "../../libraries/math/IporMath.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {ListaLendingSubstrateLib} from "./lib/ListaLendingSubstrateLib.sol";

/**
 * @title Fuse for calculating the Lista Lending balance of a Plasma Vault
 * @notice Values the Plasma Vault's positions in Lista Lending (Moolah, a Morpho Blue fork on BNB Chain) in USD,
 *         18 decimals (WAD).
 * @dev Substrates of MARKET_ID (IporFusionMarkets.LISTA_LENDING) are market words (Lista market `Id`s), collateral
 *      words (`0x01 | zeros | token`) and provider words (`0x02 | zeros | provider`), see ListaLendingSubstrateLib.
 *      The fuse runs by delegatecall in the vault context, so `address(this)` is the Plasma Vault.
 *
 *      Only market words are valued: every word that is not a market word (`!ListaLendingSubstrateLib.isMarketWord`,
 *      i.e. collateral and provider words) is skipped. For every granted market word, with the vault's raw position
 *      `(supplyShares, borrowShares, collateral)` read from Moolah:
 *      - when the position is empty, the market contributes 0 and nothing else is read. An uncreated market has an
 *        empty position, so it contributes 0;
 *      - when `supplyShares` or `borrowShares` is non-zero, the market totals are read once with
 *        `MorphoBalancesLib.expectedMarketBalances` (interest accrued up to `block.timestamp` through the IRM's
 *        `borrowRateView`, fee shares included) and, in loan token units:
 *          S = supplyShares.toAssetsDown(totalSupplyAssets, totalSupplyShares)   (rounded down)
 *          D = borrowShares.toAssetsUp(totalBorrowAssets, totalBorrowShares)     (rounded up)
 *        The net `S - D` is priced with the loan token price and added with its sign. A zero net is not priced;
 *      - when the position holds only collateral (including a donation), neither the market totals nor the IRM are
 *        read;
 *      - when `collateral` is non-zero and the collateral word of the market's `collateralToken` is granted,
 *        `collateral` is priced with the collateral token price and added. Collateral whose word is not granted
 *        contributes 0 by design (IL-9834 DA-07, DA-11), so a donation of an unapproved, unpriced token cannot block
 *        the NAV.
 *
 *      Prices come from the vault's price oracle middleware. USD value of an amount `a` of token `t`:
 *        convertToWad(a * price, decimals(t) + priceDecimals)   (rounded down when the combined decimals exceed 18)
 *
 *      Per-market floor (IL-9834 DA-04, the plain floor of IL-9479 D-020 and IL-9833 D-004): each market's signed
 *      value `(S - D) * loanPrice + approved collateral * collateralPrice` is floored at zero and the floored values
 *      are summed as uint256. Lista markets are isolated (Morpho Blue accounting): a liquidation seizes only the
 *      collateral of the position in that market and the bad debt it leaves is written off against the lenders of
 *      that market, so the vault's liability is limited per market. A market whose net is negative therefore
 *      contributes 0 instead of its shortfall: it neither lowers the value of the other markets nor makes the sum
 *      negative. The fuse does not revert for an underwater market and does not police the position. `S - D` is
 *      converted once, so the rounding of a market's value is that of a single conversion.
 *      - Mixed market (the vault supplies the loan token and borrows in the same market): the plain supply is netted
 *        against the debt although it is not collateral. This plain floor is NOT guaranteed to be conservative
 *        against what is left after a liquidation: the liquidator takes an incentive out of the collateral, and the
 *        bad debt left by the position is written off against all lenders of the market, the vault included.
 *        Example (LLTV 0.70, market supply 200, vault supply 100, vault debt 105, collateral worth 100): the fuse
 *        values the market at 95; a liquidation of the whole collateral repays about 91 and writes off about 14, and
 *        the vault's supply is then worth about 93. The value is overstated once the vault holds a large share of the
 *        market supply (already at 50% in the example) and understated when the share is small. When the mixed
 *        market is underwater it is worth 0 and steps up by the surviving supply after the write-off. Supplying and
 *        borrowing in the same market is not recommended (README); the refined mixed-market valuation can be added as
 *        a new fuse version.
 *      - Collateral word revoked while the vault has debt in the market: the collateral is hidden, the market is
 *        valued at `-(D - S) * loanPrice < 0` and contributes 0 instead of reverting. The NAV is then understated by
 *        the market's true net when it is positive (the hidden collateral minus the net debt), the conservative
 *        direction.
 *
 *      There is no try/catch: every failure reverts instead of returning a wrong value (an underwater market is not a
 *      failure, it is floored as above). Revert cases:
 *      - `IPriceOracleMiddleware.UnsupportedAsset` (from the middleware): no price source for the loan token while
 *        the net is non-zero, or for a granted collateral token while the vault holds collateral;
 *      - `IPriceOracleMiddleware.UnexpectedPriceResult` (from the middleware): a zero price or a failing feed for
 *        such a token;
 *      - any revert of the market's IRM `borrowRateView`, raised when the vault has supply or borrow shares, time has
 *        passed since the market's last update and the market has debt;
 *      - any revert of the Moolah views (`position`, `idToMarketParams`, `market`) or of a token's `decimals()`;
 *      - checked arithmetic and SafeCast overflows (unreachable for amounts bounded by uint128 and the documented
 *        token and price domain: up to 1e12 whole tokens and prices up to 1e9 USD).
 *
 *      The Moolah views used here are plain storage getters that the Lista pause does not gate, so the NAV stays
 *      readable while Moolah is paused. The fuse does not check market 7 substrates nor price sources (configuration
 *      requirements are in the README). Each occurrence of a market word in the substrate list is valued;
 *      PlasmaVaultConfigLib rejects a duplicate grant.
 */
contract ListaLendingBalanceFuse is IMarketBalanceFuse {
    using SafeCast for uint256;
    using MorphoBalancesLib for IMorpho;
    using SharesMathLib for uint256;

    /// @notice Address of this fuse contract version
    /// @dev Immutable value set in constructor, used for tracking and versioning
    address public immutable VERSION;

    /// @notice Market ID this fuse operates on
    /// @dev Immutable value set in constructor, used to retrieve market substrates (market, collateral and provider
    ///      words)
    uint256 public immutable MARKET_ID;

    /// @notice Lista Lending core contract (Moolah, Morpho-compatible)
    /// @dev Immutable value set in constructor
    IMorpho public immutable MOOLAH;

    /**
     * @notice Initializes the fuse with a market ID and the Moolah address
     * @param marketId_ The market ID used to identify the substrates (IporFusionMarkets.LISTA_LENDING)
     * @param moolah_ The address of the Lista Lending core contract (Moolah)
     * @dev Reverts with `Errors.WrongValue` when `marketId_` is zero and with `Errors.WrongAddress` when `moolah_` is
     *      the zero address
     */
    constructor(uint256 marketId_, address moolah_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (moolah_ == address(0)) {
            revert Errors.WrongAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        MOOLAH = IMorpho(moolah_);
    }

    /**
     * @notice Calculates the balance of the Plasma Vault in Lista Lending as the sum of its markets, each market valued
     *         on its own and floored at zero
     * @dev Sum over granted market words of
     *      `max(0, (S - D) * loanPrice + (collateral word granted ? collateral * collPrice : 0))`,
     *      see the contract NatSpec for the per-market floor, rounding and the full list of revert cases.
     * @return The balance of the Plasma Vault in Lista Lending in USD, 18 decimals (WAD)
     */
    function balanceOf() external view override returns (uint256) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);

        uint256 len = substrates.length;
        if (len == 0) {
            return 0;
        }

        uint256 balance;
        int256 marketNet;
        address plasmaVault = address(this);
        address priceOracleMiddleware = PlasmaVaultLib.getPriceOracleMiddleware();

        for (uint256 i; i < len; ++i) {
            /// @dev Collateral and provider words are not markets
            if (!ListaLendingSubstrateLib.isMarketWord(substrates[i])) {
                continue;
            }
            marketNet = _marketBalance(Id.wrap(substrates[i]), plasmaVault, priceOracleMiddleware);

            /// @dev An underwater market is worth zero for the vault, its shortfall is not charged to other markets
            if (marketNet > 0) {
                // Guarded by marketNet > 0, so a plain cast is exact (no SafeCast)
                balance += uint256(marketNet);
            }
        }

        return balance;
    }

    /**
     * @notice Values the Plasma Vault's position in one Lista market
     * @param id_ The Lista market id
     * @param plasmaVault_ The Plasma Vault address
     * @param priceOracleMiddleware_ The price oracle middleware of the Plasma Vault
     * @return balance The signed USD value of the position, 18 decimals (WAD); `balanceOf` floors it at zero
     * @dev Returns 0 without further reads for an empty position (including an uncreated market). The market totals
     *      (and thereby the IRM) are read only when the vault has supply or borrow shares.
     */
    function _marketBalance(
        Id id_,
        address plasmaVault_,
        address priceOracleMiddleware_
    ) private view returns (int256 balance) {
        Position memory position = MOOLAH.position(id_, plasmaVault_);

        if (position.supplyShares == 0 && position.borrowShares == 0 && position.collateral == 0) {
            return 0;
        }

        MarketParams memory marketParams = MOOLAH.idToMarketParams(id_);

        if (position.supplyShares != 0 || position.borrowShares != 0) {
            (uint256 supplyAssets, uint256 borrowAssets) = _supplyAndBorrowAssets(marketParams, position);

            if (supplyAssets > borrowAssets) {
                balance = _convertToUsd(priceOracleMiddleware_, marketParams.loanToken, supplyAssets - borrowAssets)
                    .toInt256();
            } else if (borrowAssets > supplyAssets) {
                balance = -_convertToUsd(priceOracleMiddleware_, marketParams.loanToken, borrowAssets - supplyAssets)
                    .toInt256();
            }
        }

        if (
            position.collateral != 0 &&
            ListaLendingSubstrateLib.isCollateralGranted(MARKET_ID, marketParams.collateralToken)
        ) {
            balance += _convertToUsd(priceOracleMiddleware_, marketParams.collateralToken, position.collateral)
                .toInt256();
        }
    }

    /**
     * @notice Converts the vault's supply and borrow shares into loan token assets after expected interest accrual
     * @param marketParams_ The market parameters
     * @param position_ The vault's raw position in the market
     * @return supplyAssets Supply assets in loan token units, rounded down
     * @return borrowAssets Borrow assets in loan token units, rounded up
     * @dev One `expectedMarketBalances` read (Moolah `market`, no storage-slot reads). Reverts when the market's IRM
     *      `borrowRateView` reverts.
     */
    function _supplyAndBorrowAssets(
        MarketParams memory marketParams_,
        Position memory position_
    ) private view returns (uint256 supplyAssets, uint256 borrowAssets) {
        (
            uint256 totalSupplyAssets,
            uint256 totalSupplyShares,
            uint256 totalBorrowAssets,
            uint256 totalBorrowShares
        ) = MOOLAH.expectedMarketBalances(marketParams_);

        supplyAssets = position_.supplyShares.toAssetsDown(totalSupplyAssets, totalSupplyShares);
        borrowAssets = uint256(position_.borrowShares).toAssetsUp(totalBorrowAssets, totalBorrowShares);
    }

    /**
     * @notice Converts an asset amount to its USD value, 18 decimals (WAD)
     * @param priceOracleMiddleware_ The price oracle middleware
     * @param asset_ The asset
     * @param amount_ The amount in the asset's units (non-zero)
     * @return The USD value, 18 decimals (WAD), rounded down
     * @dev Reverts with the middleware's `UnsupportedAsset` or `UnexpectedPriceResult` when the asset has no price
     *      source or a zero price
     */
    function _convertToUsd(
        address priceOracleMiddleware_,
        address asset_,
        uint256 amount_
    ) private view returns (uint256) {
        (uint256 price, uint256 priceDecimals) = IPriceOracleMiddleware(priceOracleMiddleware_).getAssetPrice(asset_);

        return IporMath.convertToWad(amount_ * price, IERC20Metadata(asset_).decimals() + priceDecimals);
    }
}
