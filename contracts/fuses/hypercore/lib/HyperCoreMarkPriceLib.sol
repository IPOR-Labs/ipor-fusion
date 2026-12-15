// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreLib} from "./HyperCoreLib.sol";

/// @title HyperCoreMarkPriceLib
/// @notice The one definition of a HyperCore perp mark price with 18 decimals (WAD), in units of the dex collateral
///         token (USDC on the native dex). Used by `HyperCorePerpMarkPriceFeed`, which converts it to USD with the
///         quote-asset price of the calling middleware, and by the reference price gate of the gated capital-flow
///         pre-hooks, which compares this USDC-quoted mark itself with the USD reference (the gate is unchanged), so
///         the gate price and the feed price differ by the USDC/USD price.
/// @dev Scale. The mark precompile (0x806) returns a raw perp price with `6 - szDecimals` decimals
///      (human price = raw / 10^(6 - szDecimals)). The raw -> 1e8 step reuses `HyperCoreLib.perpPxToPx1e8`
///      (raw * 10^(2 + szDecimals), the scale rule verified on mainnet in IL-8536) and this library scales 1e8 -> 1e18,
///      so the result is raw * 10^(12 + szDecimals). Example: HYPE (read index 159, szDecimals 2), raw 687150 ->
///      687150 * 10^14 = 68.7150e18. The result is at most (2^64 - 1) * 10^20, so it fits in uint256 and in int256.
///
///      Read index, not action asset. `perpIndex` is the index the read precompiles take: for native markets it
///      equals the action asset, for HIP-3 markets it is `dex * 10000 + market index`, while CoreWriter orders use
///      `100000 + dex * 10000 + market index` (see `HyperCoreAssetIdLib.readIndexOf`). A wrong index makes the read
///      fail or returns the price of another market.
///
///      szDecimals. The value must be the market's `perpAssetInfo().szDecimals` (0x80A). This library cannot detect a
///      wrong value: each unit of error shifts the price by a factor of ten. Callers pass a value fixed at deployment
///      and verified off-chain (no precompile read at construction, see `HyperCorePerpMarkPriceFeed`).
///
///      Quote. The mark is quoted in the dex collateral token (USDC on the native dex); this library does not
///      convert it to USD, the feed does with the middleware's quote-asset price. There is no clamp, no smoothing
///      and no timestamp: the value is the live
///      mark of the HyperCore state the current EVM block reads.
///
///      Failure. A failed or empty precompile read reverts `HyperCoreLib.HyperCorePrecompileFailed(0x806)` (the read
///      is bounded by `HyperCoreLib.PRECOMPILE_GAS`), a zero mark reverts `HyperCoreMarkPriceZero`. A price of zero
///      is never returned.
library HyperCoreMarkPriceLib {
    /// @notice Highest accepted `szDecimals`; the same bound as `HyperCoreLib.perpPxToPx1e8`.
    uint8 internal constant MAX_SZ_DECIMALS = 8;

    /// @notice Decimals of the price returned by `markPriceWad`.
    uint8 internal constant MARK_PRICE_DECIMALS = 18;

    /// @dev Scale factor from the 1e8 `limitPx` scale of `HyperCoreLib.perpPxToPx1e8` to 18 decimals.
    uint256 private constant PX_1E8_TO_WAD = 1e10;

    /// @notice `szDecimals` exceeds `MAX_SZ_DECIMALS`.
    error HyperCoreMarkPriceInvalidSzDecimals(uint8 szDecimals);
    /// @notice The mark precompile returned zero for `perpIndex`.
    error HyperCoreMarkPriceZero(uint32 perpIndex);

    /// @notice Live mark price of the perp market at read index `perpIndex_` in the dex collateral token with 18 decimals.
    /// @dev Reverts `HyperCoreMarkPriceInvalidSzDecimals` when `szDecimals_ > MAX_SZ_DECIMALS` (checked before the
    ///      read), `HyperCoreLib.HyperCorePrecompileFailed(0x806)` when the read fails or returns no data, and
    ///      `HyperCoreMarkPriceZero(perpIndex_)` when the mark is zero.
    /// @param perpIndex_ Read index of the perp market (not the CoreWriter action asset for HIP-3 markets).
    /// @param szDecimals_ The market's `szDecimals`.
    /// @return priceWad Mark price, raw * 10^(12 + szDecimals_).
    function markPriceWad(uint32 perpIndex_, uint8 szDecimals_) internal view returns (uint256 priceWad) {
        validateSzDecimals(szDecimals_);
        uint64 rawMarkPx = HyperCoreLib.markPx(perpIndex_);
        if (rawMarkPx == 0) {
            revert HyperCoreMarkPriceZero(perpIndex_);
        }
        priceWad = HyperCoreLib.perpPxToPx1e8(rawMarkPx, szDecimals_) * PX_1E8_TO_WAD;
    }

    /// @notice Reverts `HyperCoreMarkPriceInvalidSzDecimals` when `szDecimals_ > MAX_SZ_DECIMALS`.
    /// @param szDecimals_ The market's `szDecimals`.
    function validateSzDecimals(uint8 szDecimals_) internal pure {
        if (szDecimals_ > MAX_SZ_DECIMALS) {
            revert HyperCoreMarkPriceInvalidSzDecimals(szDecimals_);
        }
    }
}
