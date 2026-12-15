// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title HyperCoreSpotOrderMathLib
/// @notice Pure arithmetic of HyperCore spot limit orders (IL-9771): the reference price band, the reference price
///         in the quote token, the Core wei balances an order needs and the USD value of a spot balance.
/// @dev Units:
///      - `limitPx_` and `sz_` are CoreWriter order fields: 1e8 times the human price (quote token per base token)
///        and 1e8 times the human size (base token). Raw prices of the read precompiles (0x806, 0x807, 0x808) use
///        a different scale and must never be passed here.
///      - Oracle prices are USD prices with their own decimals (`price / 10^decimals` USD per whole token), as
///        returned by the vault price oracle middleware.
///      - Core wei amounts have `TokenInfo.weiDecimals` decimals.
///      Rounding always goes against the order: the band checks are exact (no rounding at all), while the reference
///      price, the required balances and the USD value round up. No function wraps or panics: a zero oracle price,
///      decimals above `MAX_DECIMALS`, a band above `BPS_DENOMINATOR` or a result that does not fit in uint256
///      revert with an error of this library. The band checks compare 512-bit products, so they never overflow.
library HyperCoreSpotOrderMathLib {
    /// @dev Basis points in 100%; the largest band the band checks accept
    uint256 internal constant BPS_DENOMINATOR = 10_000;
    /// @dev Largest accepted number of decimals of an oracle price or of a Core wei amount
    uint256 internal constant MAX_DECIMALS = 36;

    /// @dev Decimals of the CoreWriter `limitPx` and `sz` fields
    uint256 private constant _PX_DECIMALS = 8;
    /// @dev Scale of the CoreWriter `limitPx` and `sz` fields
    uint256 private constant _PX_SCALE = 1e8;
    /// @dev Decimals of a USD amount returned by `valueUsd6Ceil`
    uint256 private constant _USD6_DECIMALS = 6;

    /// @notice An oracle price passed to the library is zero.
    error HyperCoreSpotOrderMathZeroPrice();
    /// @notice An oracle price or Core wei decimals value is above `MAX_DECIMALS`.
    error HyperCoreSpotOrderMathDecimalsOutOfRange(uint256 decimals);
    /// @notice The band is above `BPS_DENOMINATOR` (100%).
    error HyperCoreSpotOrderMathInvalidBps(uint256 bps);
    /// @notice The exact result does not fit in uint256.
    error HyperCoreSpotOrderMathOverflow();

    /// @notice Checks the ceiling of a buy: the limit price is at most the reference price plus `bps_`.
    /// @dev Exact cross-multiplication without division or rounding, both products in 512 bits:
    ///      `limitPx * quotePrice * 10^baseDecimals * 10_000 <= basePrice * 10^quoteDecimals * 1e8 * (10_000 + bps)`,
    ///      where the reference price is `(basePrice / 10^baseDecimals) / (quotePrice / 10^quoteDecimals)` quote
    ///      tokens per base token. A buy has only a ceiling: any limit price below it passes.
    ///      Checks in order: base price, base decimals, quote price, quote decimals, band.
    /// @param limitPx_ Order limit price, 1e8 times quote tokens per base token
    /// @param basePrice_ Oracle USD price of the base token
    /// @param baseDecimals_ Decimals of `basePrice_`
    /// @param quotePrice_ Oracle USD price of the quote token
    /// @param quoteDecimals_ Decimals of `quotePrice_`
    /// @param bps_ Allowed deviation from the reference price, in basis points (0 to 10_000)
    /// @return True when the limit price is within the band
    /// @custom:revert HyperCoreSpotOrderMathZeroPrice when a price is zero
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when decimals are above `MAX_DECIMALS`
    /// @custom:revert HyperCoreSpotOrderMathInvalidBps when `bps_` is above `BPS_DENOMINATOR`
    function isBuyWithinBand(
        uint64 limitPx_,
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_,
        uint256 bps_
    ) internal pure returns (bool) {
        _validateBandInputs(basePrice_, baseDecimals_, quotePrice_, quoteDecimals_, bps_);
        (uint256 limitHigh, uint256 limitLow) = _limitSide(limitPx_, baseDecimals_, quotePrice_);
        (uint256 referenceHigh, uint256 referenceLow) = _referenceSide(
            basePrice_,
            quoteDecimals_,
            BPS_DENOMINATOR + bps_
        );
        return limitHigh < referenceHigh || (limitHigh == referenceHigh && limitLow <= referenceLow);
    }

    /// @notice Checks the floor of a sell: the limit price is at least the reference price minus `bps_`.
    /// @dev Exact cross-multiplication without division or rounding, both products in 512 bits:
    ///      `limitPx * quotePrice * 10^baseDecimals * 10_000 >= basePrice * 10^quoteDecimals * 1e8 * (10_000 - bps)`.
    ///      A sell has only a floor: any limit price above it passes; with `bps_ == 10_000` every price passes.
    ///      Checks in order: base price, base decimals, quote price, quote decimals, band.
    /// @param limitPx_ Order limit price, 1e8 times quote tokens per base token
    /// @param basePrice_ Oracle USD price of the base token
    /// @param baseDecimals_ Decimals of `basePrice_`
    /// @param quotePrice_ Oracle USD price of the quote token
    /// @param quoteDecimals_ Decimals of `quotePrice_`
    /// @param bps_ Allowed deviation from the reference price, in basis points (0 to 10_000)
    /// @return True when the limit price is within the band
    /// @custom:revert HyperCoreSpotOrderMathZeroPrice when a price is zero
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when decimals are above `MAX_DECIMALS`
    /// @custom:revert HyperCoreSpotOrderMathInvalidBps when `bps_` is above `BPS_DENOMINATOR`
    function isSellWithinBand(
        uint64 limitPx_,
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_,
        uint256 bps_
    ) internal pure returns (bool) {
        _validateBandInputs(basePrice_, baseDecimals_, quotePrice_, quoteDecimals_, bps_);
        (uint256 limitHigh, uint256 limitLow) = _limitSide(limitPx_, baseDecimals_, quotePrice_);
        (uint256 referenceHigh, uint256 referenceLow) = _referenceSide(
            basePrice_,
            quoteDecimals_,
            BPS_DENOMINATOR - bps_
        );
        return limitHigh > referenceHigh || (limitHigh == referenceHigh && limitLow >= referenceLow);
    }

    /// @notice Reference price of the base token in quote tokens, 1e8 scale (the CoreWriter `limitPx` scale),
    ///         rounded up.
    /// @dev `ceil(basePrice * 10^(quoteDecimals + 8) / (quotePrice * 10^baseDecimals))`, exact: the powers of ten
    ///      are cancelled first; when the denominator keeps a power of ten the nested ceiling
    ///      `ceil(ceil(x / 10^k) / quotePrice)` equals the single ceiling. The result can exceed uint64.
    ///      Checks in order: base price, base decimals, quote price, quote decimals.
    /// @param basePrice_ Oracle USD price of the base token
    /// @param baseDecimals_ Decimals of `basePrice_`
    /// @param quotePrice_ Oracle USD price of the quote token
    /// @param quoteDecimals_ Decimals of `quotePrice_`
    /// @return Reference price, 1e8 times quote tokens per base token, rounded up
    /// @custom:revert HyperCoreSpotOrderMathZeroPrice when a price is zero
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when decimals are above `MAX_DECIMALS`
    /// @custom:revert HyperCoreSpotOrderMathOverflow when the result does not fit in uint256
    function referencePx1e8Ceil(
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_
    ) internal pure returns (uint256) {
        _validatePrices(basePrice_, baseDecimals_, quotePrice_, quoteDecimals_);
        uint256 numeratorDecimals = quoteDecimals_ + _PX_DECIMALS;
        if (numeratorDecimals >= baseDecimals_) {
            return _mulDivCeil(basePrice_, _pow10(numeratorDecimals - baseDecimals_), quotePrice_);
        }
        return Math.ceilDiv(Math.ceilDiv(basePrice_, _pow10(baseDecimals_ - numeratorDecimals)), quotePrice_);
    }

    /// @notice Quote token amount in Core wei that a buy of `sz_` at `limitPx_` needs, rounded up.
    /// @dev `ceil(sz * limitPx * 10^quoteWeiDecimals / 1e16)`. With `sz` and `limitPx` below 2^64 and at most
    ///      `MAX_DECIMALS` decimals the product stays below 2^248, so it cannot overflow.
    /// @param sz_ Order size, 1e8 times base tokens
    /// @param limitPx_ Order limit price, 1e8 times quote tokens per base token
    /// @param quoteWeiDecimals_ `TokenInfo.weiDecimals` of the quote token
    /// @return Required quote balance in Core wei, rounded up
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when `quoteWeiDecimals_` is above `MAX_DECIMALS`
    function quoteWeiRequired(uint64 sz_, uint64 limitPx_, uint256 quoteWeiDecimals_) internal pure returns (uint256) {
        _requireDecimals(quoteWeiDecimals_);
        return Math.ceilDiv(uint256(sz_) * limitPx_ * _pow10(quoteWeiDecimals_), _PX_SCALE * _PX_SCALE);
    }

    /// @notice Base token amount in Core wei of an order size, rounded up.
    /// @dev `ceil(sz * 10^baseWeiDecimals / 1e8)`; used for the balance a sell needs and for the balance cap of a buy,
    ///      so rounding up goes against the order in both. It cannot overflow (`sz` below 2^64).
    /// @param sz_ Order size, 1e8 times base tokens
    /// @param baseWeiDecimals_ `TokenInfo.weiDecimals` of the base token
    /// @return Base token amount in Core wei, rounded up
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when `baseWeiDecimals_` is above `MAX_DECIMALS`
    function baseWeiOf(uint64 sz_, uint256 baseWeiDecimals_) internal pure returns (uint256) {
        _requireDecimals(baseWeiDecimals_);
        return Math.ceilDiv(uint256(sz_) * _pow10(baseWeiDecimals_), _PX_SCALE);
    }

    /// @notice USD value with 6 decimals of a Core wei amount at an oracle USD price, rounded up.
    /// @dev `ceil(amountWei * price * 1e6 / 10^(weiDecimals + priceDecimals))`, exact, with a 512-bit product.
    ///      Checks in order: wei decimals, price, price decimals.
    /// @param amountWei_ Amount in Core wei of the token
    /// @param weiDecimals_ `TokenInfo.weiDecimals` of the token
    /// @param price_ Oracle USD price of the token
    /// @param priceDecimals_ Decimals of `price_`
    /// @return USD value with 6 decimals, rounded up
    /// @custom:revert HyperCoreSpotOrderMathZeroPrice when `price_` is zero
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange when decimals are above `MAX_DECIMALS`
    /// @custom:revert HyperCoreSpotOrderMathOverflow when the result does not fit in uint256
    function valueUsd6Ceil(
        uint256 amountWei_,
        uint256 weiDecimals_,
        uint256 price_,
        uint256 priceDecimals_
    ) internal pure returns (uint256) {
        _requireDecimals(weiDecimals_);
        _requirePrice(price_);
        _requireDecimals(priceDecimals_);
        uint256 decimals = weiDecimals_ + priceDecimals_;
        if (decimals >= _USD6_DECIMALS) {
            return _mulDivCeil(amountWei_, price_, _pow10(decimals - _USD6_DECIMALS));
        }
        (bool fits, uint256 value) = Math.tryMul(_mulDivCeil(amountWei_, price_, 1), _pow10(_USD6_DECIMALS - decimals));
        if (!fits) revert HyperCoreSpotOrderMathOverflow();
        return value;
    }

    /// @dev Left side of both band checks: `limitPx * 10^baseDecimals * 10_000 * quotePrice` in 512 bits.
    ///      The first factor stays below 2^64 * 10^36 * 2^14 < 2^198, so only the last product needs 512 bits.
    function _limitSide(
        uint64 limitPx_,
        uint256 baseDecimals_,
        uint256 quotePrice_
    ) private pure returns (uint256 high, uint256 low) {
        return _mul512(uint256(limitPx_) * _pow10(baseDecimals_) * BPS_DENOMINATOR, quotePrice_);
    }

    /// @dev Right side of both band checks: `basePrice * 10^quoteDecimals * 1e8 * bandBps` in 512 bits.
    ///      The second factor stays below 10^36 * 1e8 * 2 * 10^4 < 2^162, so only the last product needs 512 bits.
    function _referenceSide(
        uint256 basePrice_,
        uint256 quoteDecimals_,
        uint256 bandBps_
    ) private pure returns (uint256 high, uint256 low) {
        return _mul512(basePrice_, _pow10(quoteDecimals_) * _PX_SCALE * bandBps_);
    }

    function _validateBandInputs(
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_,
        uint256 bps_
    ) private pure {
        _validatePrices(basePrice_, baseDecimals_, quotePrice_, quoteDecimals_);
        if (bps_ > BPS_DENOMINATOR) revert HyperCoreSpotOrderMathInvalidBps(bps_);
    }

    function _validatePrices(
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_
    ) private pure {
        _requirePrice(basePrice_);
        _requireDecimals(baseDecimals_);
        _requirePrice(quotePrice_);
        _requireDecimals(quoteDecimals_);
    }

    function _requirePrice(uint256 price_) private pure {
        if (price_ == 0) revert HyperCoreSpotOrderMathZeroPrice();
    }

    function _requireDecimals(uint256 decimals_) private pure {
        if (decimals_ > MAX_DECIMALS) revert HyperCoreSpotOrderMathDecimalsOutOfRange(decimals_);
    }

    /// @dev Callers pass at most `2 * MAX_DECIMALS` (72), so the power always fits in uint256.
    function _pow10(uint256 exponent_) private pure returns (uint256) {
        return uint256(10) ** exponent_;
    }

    /// @dev `ceil(x * y / denominator)` with a 512-bit product; reverts with the library error when the result does not
    ///      fit in uint256 instead of `Math.mulDiv`'s own error or a panic. `denominator_` is never zero here.
    function _mulDivCeil(uint256 x_, uint256 y_, uint256 denominator_) private pure returns (uint256 result) {
        (uint256 high, ) = _mul512(x_, y_);
        // floor(x * y / denominator) < 2^256 exactly when the high word of x * y is below the denominator
        if (high >= denominator_) revert HyperCoreSpotOrderMathOverflow();
        result = Math.mulDiv(x_, y_, denominator_);
        if (mulmod(x_, y_, denominator_) != 0) {
            if (result == type(uint256).max) revert HyperCoreSpotOrderMathOverflow();
            unchecked {
                ++result;
            }
        }
    }

    /// @dev Full product `x * y = high * 2^256 + low` (Chinese remainder theorem on mod 2^256 and mod 2^256 - 1).
    function _mul512(uint256 x_, uint256 y_) private pure returns (uint256 high, uint256 low) {
        unchecked {
            uint256 mm = mulmod(x_, y_, type(uint256).max);
            low = x_ * y_;
            high = mm - low - (mm < low ? 1 : 0);
        }
    }
}
