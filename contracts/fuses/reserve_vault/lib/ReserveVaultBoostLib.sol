// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ReserveVaultBoostLib
/// @notice USD conversion, rounded up, used by the reserve vault balance fuse
/// @dev The library keeps the name of the earlier valuation-boost mechanism, which no longer exists: the name stays
///      so that the source and the deployed bytecode of `ReserveVaultBalanceFuse`, which imports this library, stay
///      unchanged. Only the conversion remains.
/// @author IPOR Labs
library ReserveVaultBoostLib {
    /// @notice Thrown when a non-zero amount is converted to USD with a zero price
    error ReserveVaultUsdConversionZeroPrice();

    /// @dev Decimals of the USD values returned by balance fuses (WAD)
    uint256 private constant WAD_DECIMALS = 18;

    /// @notice Converts an asset amount to a USD value in WAD (18 decimals), rounded up, so that the vault books back
    ///         at least the amount
    /// @dev Computes ceil(amount * price * 10^18 / 10^(assetDecimals + priceDecimals)) with `Math.mulDiv` rounding up.
    ///      Why up: `PlasmaVaultMarketsLib.updateMarketsBalances` converts the USD value of a balance fuse back to the
    ///      underlying with floor divisions, booked = floor(floor(usd * 10^priceDecimals / price) / 10^(18 - assetDecimals)),
    ///      and for assetDecimals > 18 it multiplies floor(usd * 10^priceDecimals / price) by 10^(assetDecimals - 18).
    ///      A floor here would book one wei less than the amount whenever the price is not on the asset's grid.
    /// @dev Bounds for assetDecimals <= 18. Let q = price * 10^(18 - assetDecimals), the value of one asset wei in USD
    ///      WAD units multiplied by 10^priceDecimals. Then:
    ///      - booked >= amount, always;
    ///      - booked <= amount + ceil(10^priceDecimals / q) - 1, so the excess is below the asset value of one USD WAD
    ///        unit;
    ///      - precision domain: when q >= 10^priceDecimals (one asset wei is worth at least one USD WAD unit) the result
    ///        is exact, booked == amount. A 6-decimal asset is inside the domain at any price of at least 1e-12 USD.
    ///      Outside the domain no exact representation exists: an 18-decimal asset, amount 1 wei and price 0.1 USD book
    ///      10 wei.
    /// @dev Bounds for assetDecimals > 18. The vault books only multiples of g = 10^(assetDecimals - 18) wei, so the
    ///      amount is first rounded up to that grain, which adds a second quantisation step:
    ///      usd = ceil(ceil(amount / g) * price / 10^priceDecimals). Then:
    ///      - booked >= amount, always;
    ///      - booked <= ceil(amount / g) * g + (ceil(10^priceDecimals / price) - 1) * g;
    ///      - when price >= 10^priceDecimals the result is exact to the grain, booked == ceil(amount / g) * g.
    ///      A single rounding of the unscaled amount would not be enough: 24 decimals, amount 1.5e6 wei, price 3 USD
    ///      (8 decimals) would book 1e6 wei.
    /// @dev Sum amounts of the same asset before converting them: one conversion of the sum keeps the exactness inside
    ///      the precision domain, while a sum of separately rounded-up values can exceed the summed amount.
    /// @dev Returns 0 for a zero amount without checking the price; reverts with `ReserveVaultUsdConversionZeroPrice`
    ///      for a non-zero amount and a zero price, and on arithmetic overflow.
    /// @param amount_ The amount of the asset, in the asset's decimals
    /// @param price_ The USD price of one whole asset unit, in `priceDecimals_` decimals
    /// @param priceDecimals_ The decimals of `price_`
    /// @param assetDecimals_ The decimals of the asset
    /// @return The USD value in WAD, rounded up
    function convertToUsdWadRoundUp(
        uint256 amount_,
        uint256 price_,
        uint256 priceDecimals_,
        uint256 assetDecimals_
    ) internal pure returns (uint256) {
        if (amount_ == 0) {
            return 0;
        }

        if (price_ == 0) {
            revert ReserveVaultUsdConversionZeroPrice();
        }

        if (assetDecimals_ > WAD_DECIMALS) {
            uint256 amountInWad = Math.ceilDiv(amount_, 10 ** (assetDecimals_ - WAD_DECIMALS));
            return Math.mulDiv(amountInWad, price_, 10 ** priceDecimals_, Math.Rounding.Ceil);
        }

        return
            Math.mulDiv(
                amount_,
                price_ * 10 ** (WAD_DECIMALS - assetDecimals_),
                10 ** priceDecimals_,
                Math.Rounding.Ceil
            );
    }
}
