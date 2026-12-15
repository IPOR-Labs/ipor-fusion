// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IMorpho, MarketParams, Market, Position, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {IIrm} from "@morpho-org/morpho-blue/src/interfaces/IIrm.sol";
import {MathLib} from "@morpho-org/morpho-blue/src/libraries/MathLib.sol";
import {SharesMathLib} from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";

/// @title ListaLendingNavCalculator
/// @notice Independent NAV calculator for the Lista fork tests. It does not call `ListaLendingBalanceFuse`: it reads
///         the raw `position` and `market` of the core, accrues interest to `block.timestamp` with its own code
///         (the IRM `borrowRateView`, Taylor-compounded rate, fee shares), converts shares to assets with
///         `SharesMathLib` and values the result with the given prices.
/// @dev Same conventions as the Morpho Blue math the fuse relies on: supply assets round down, borrow assets round up.
///      Value of `amount` of a token with `d` decimals at price `p` with `pd` decimals is
///      `amount * p` scaled to WAD from `d + pd` decimals, rounded down. A zero net loan amount is not priced.
library ListaLendingNavCalculator {
    using MathLib for uint256;
    using SharesMathLib for uint256;

    /// @notice The arrays passed to `navUsd` have different lengths.
    error LengthMismatch();

    /// @notice The summed value is negative (the fuse floors each market at zero and never sums a negative total; this guard only flags a test mistake).
    /// @param total The negative total.
    error NegativeNav(int256 total);

    /// @notice Position of an account in a market, in token units after interest accrual.
    /// @param supplyAssets Supply assets (loan token), rounded down.
    /// @param borrowAssets Borrow assets (loan token), rounded up.
    /// @param collateral Collateral (collateral token), raw.
    struct Assets {
        uint256 supplyAssets;
        uint256 borrowAssets;
        uint256 collateral;
    }

    /// @notice Reads the account's position and returns supply and borrow assets with interest accrued up to
    ///         `block.timestamp`.
    /// @param core_ The Moolah core.
    /// @param id_ The market id.
    /// @param account_ The account (the vault).
    /// @return The position in token units.
    function assetsOf(IMorpho core_, Id id_, address account_) internal view returns (Assets memory) {
        Position memory position = core_.position(id_, account_);

        Assets memory result;
        result.collateral = position.collateral;

        if (position.supplyShares == 0 && position.borrowShares == 0) {
            return result;
        }

        (
            uint256 totalSupplyAssets,
            uint256 totalSupplyShares,
            uint256 totalBorrowAssets,
            uint256 totalBorrowShares
        ) = _accruedTotals(core_, id_);

        result.supplyAssets = position.supplyShares.toAssetsDown(totalSupplyAssets, totalSupplyShares);
        result.borrowAssets = uint256(position.borrowShares).toAssetsUp(totalBorrowAssets, totalBorrowShares);
        return result;
    }

    /// @notice Signed USD value (WAD) of the account's position in one market, read from the vault's price middleware.
    /// @dev Prices are read conditionally, like the balance fuse does: the loan token price only for a non-zero
    ///      `supply - borrow`, the collateral price only when `countCollateral_` is true and the collateral is non-zero.
    ///      A donated collateral token without a price therefore never makes this function revert.
    /// @param core_ The Moolah core.
    /// @param id_ The market id.
    /// @param account_ The account (the vault).
    /// @param middleware_ The vault's price oracle middleware.
    /// @param countCollateral_ Whether the collateral is part of the NAV (the collateral word is granted).
    /// @return The `(supply - borrow) * loanPrice + collateral * collateralPrice` value, collateral only if counted.
    function marketValueUsd(
        IMorpho core_,
        Id id_,
        address account_,
        IPriceOracleMiddleware middleware_,
        bool countCollateral_
    ) internal view returns (int256) {
        Assets memory assets = assetsOf(core_, id_, account_);
        bool hasNet = assets.supplyAssets != assets.borrowAssets;
        bool hasCollateral = countCollateral_ && assets.collateral != 0;
        if (!hasNet && !hasCollateral) {
            return 0;
        }

        MarketParams memory params = core_.idToMarketParams(id_);

        int256 value;
        if (hasNet) {
            (uint256 loanPrice, uint256 loanPriceDecimals) = middleware_.getAssetPrice(params.loanToken);
            if (assets.supplyAssets > assets.borrowAssets) {
                value = int256(
                    _toWad(assets.supplyAssets - assets.borrowAssets, params.loanToken, loanPrice, loanPriceDecimals)
                );
            } else {
                value = -int256(
                    _toWad(assets.borrowAssets - assets.supplyAssets, params.loanToken, loanPrice, loanPriceDecimals)
                );
            }
        }

        if (hasCollateral) {
            (uint256 collateralPrice, uint256 collateralPriceDecimals) = middleware_.getAssetPrice(
                params.collateralToken
            );
            value += int256(
                _toWad(assets.collateral, params.collateralToken, collateralPrice, collateralPriceDecimals)
            );
        }
        return value;
    }

    /// @notice Total NAV (WAD) of the account over several markets, each market floored at zero like the balance fuse.
    /// @param core_ The Moolah core.
    /// @param ids_ The market ids the vault holds a grant for.
    /// @param account_ The account (the vault).
    /// @param middleware_ The vault's price oracle middleware.
    /// @param countCollateral_ Whether the collateral of the market at the same index is counted.
    /// @return nav The sum of `max(0, marketValue)` as an unsigned WAD.
    function navUsdFloored(
        IMorpho core_,
        Id[] memory ids_,
        address account_,
        IPriceOracleMiddleware middleware_,
        bool[] memory countCollateral_
    ) internal view returns (uint256 nav) {
        if (ids_.length != countCollateral_.length) {
            revert LengthMismatch();
        }
        for (uint256 i; i < ids_.length; ++i) {
            int256 value = marketValueUsd(core_, ids_[i], account_, middleware_, countCollateral_[i]);
            if (value > 0) {
                nav += uint256(value);
            }
        }
    }

    /// @notice Total NAV (WAD) of the account over several markets without flooring; a negative total reverts as a test guard.
    /// @param core_ The Moolah core.
    /// @param ids_ The market ids the vault holds a grant for.
    /// @param account_ The account (the vault).
    /// @param middleware_ The vault's price oracle middleware.
    /// @param countCollateral_ Whether the collateral of the market at the same index is counted.
    /// @return nav The summed value as an unsigned WAD.
    function navUsd(
        IMorpho core_,
        Id[] memory ids_,
        address account_,
        IPriceOracleMiddleware middleware_,
        bool[] memory countCollateral_
    ) internal view returns (uint256 nav) {
        if (ids_.length != countCollateral_.length) {
            revert LengthMismatch();
        }
        int256 total;
        for (uint256 i; i < ids_.length; ++i) {
            total += marketValueUsd(core_, ids_[i], account_, middleware_, countCollateral_[i]);
        }
        if (total < 0) {
            revert NegativeNav(total);
        }
        nav = uint256(total);
    }

    /// @dev Market totals with interest accrued to `block.timestamp`, using the core's own accrual formula.
    function _accruedTotals(
        IMorpho core_,
        Id id_
    )
        private
        view
        returns (
            uint256 totalSupplyAssets,
            uint256 totalSupplyShares,
            uint256 totalBorrowAssets,
            uint256 totalBorrowShares
        )
    {
        Market memory m = core_.market(id_);

        totalSupplyAssets = m.totalSupplyAssets;
        totalSupplyShares = m.totalSupplyShares;
        totalBorrowAssets = m.totalBorrowAssets;
        totalBorrowShares = m.totalBorrowShares;

        uint256 elapsed = block.timestamp - m.lastUpdate;
        if (elapsed == 0) {
            return (totalSupplyAssets, totalSupplyShares, totalBorrowAssets, totalBorrowShares);
        }

        MarketParams memory params = core_.idToMarketParams(id_);
        if (params.irm == address(0)) {
            return (totalSupplyAssets, totalSupplyShares, totalBorrowAssets, totalBorrowShares);
        }

        uint256 borrowRate = IIrm(params.irm).borrowRateView(params, m);
        uint256 interest = totalBorrowAssets.wMulDown(borrowRate.wTaylorCompounded(elapsed));
        totalBorrowAssets += interest;
        totalSupplyAssets += interest;

        if (m.fee != 0) {
            uint256 feeAmount = interest.wMulDown(m.fee);
            uint256 feeShares = feeAmount.toSharesDown(totalSupplyAssets - feeAmount, totalSupplyShares);
            totalSupplyShares += feeShares;
        }
    }

    function _toWad(
        uint256 amount_,
        address token_,
        uint256 price_,
        uint256 priceDecimals_
    ) private view returns (uint256) {
        uint256 decimals = IERC20Metadata(token_).decimals() + priceDecimals_;
        uint256 scaled = amount_ * price_;
        if (decimals == 18) {
            return scaled;
        } else if (decimals > 18) {
            return scaled / 10 ** (decimals - 18);
        }
        return scaled * 10 ** (18 - decimals);
    }
}
