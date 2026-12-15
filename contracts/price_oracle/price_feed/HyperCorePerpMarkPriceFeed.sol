// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPriceFeed} from "./IPriceFeed.sol";
import {IPriceOracleMiddleware} from "../IPriceOracleMiddleware.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {HyperCoreMarkPriceLib} from "../../fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";

/// @title HyperCorePerpMarkPriceFeed
/// @notice USD price of the base asset of one HyperCore perp market, read live from the HyperCore mark price
///         precompile (0x806) and reported with 18 decimals. Registered as the source of an EVM asset (e.g. WHYPE for
///         HYPE, read index 159), it values a spot long with the same mark HyperCore uses for the perp position, so a
///         long priced by this feed and a short perp on the same market move together.
/// @dev USD price = mark (in units of the market's quote asset, the dex collateral token, USDC on the native dex)
///      times the USD price of that quote asset. The quote-asset price comes from the calling middleware, exactly as
///      in `ERC4626PriceFeed`: `IPriceOracleMiddleware(msg.sender).getAssetPrice(QUOTE_ASSET)`. The feed must
///      therefore be called by `PriceOracleMiddleware` or `PriceOracleMiddlewareManager`; a direct read must use the
///      middleware address as the sender (for example `cast call --from <middleware>`), any other caller reverts.
///      The perp-equity leg of `HyperCoreValuationLib` is priced with the same middleware USDC price, so a USDC
///      depeg moves the WHYPE leg and the perp-equity leg alike.
///
///      The same-USDC-price guarantee holds only when (a) the feed is registered as the source of the gated asset
///      (WHYPE) directly in the price oracle the vault uses, that is its own `PriceOracleMiddlewareManager`, or the
///      base `PriceOracleMiddleware` only when the vault uses the base directly with no manager, and (b)
///      `QUOTE_ASSET` is the EVM asset the vault maps to `SpotToken(0)` (USDC) and is priced by that same oracle.
///      Hazard: if the feed is registered only in the base middleware and the vault's manager has no WHYPE source,
///      the manager falls back to the base, `msg.sender` is the base and the feed uses the base USDC price while the
///      perp-equity leg uses the manager's, which may override USDC with another source (mark 70, base USDC 1.00,
///      manager USDC 0.99: WHYPE 70 instead of 69.30, NAV overstated). The installer must register the feed in the
///      vault's manager.
///
///      The quote asset needs its own price source in that middleware and must never be priced by this feed
///      (recursion). A zero quote price reverts `Errors.UnsupportedQuoteCurrencyFromOracle`.
///
///      The mark is `HyperCoreMarkPriceLib.markPriceWad` (raw mark * 10^(12 + SZ_DECIMALS), quote-asset units). The
///      reference price gate of the gated capital-flow pre-hooks compares that quote-denominated mark itself with the
///      USD reference; the gate is not changed.
///
///      `PERP_INDEX` is the read index of the market (for native markets equal to the CoreWriter action asset, for
///      HIP-3 markets `dex * 10000 + market index`), not the HIP-3 action asset.
///
///      No timestamp: HyperCore prices carry none, so `latestRoundData` returns zero for `roundId`, `startedAt`,
///      `updatedAt` and `answeredInRound` and does not fake one. A consumer that checks the answer age (for example
///      the reference gate of the gated pre-hooks or `ChainlinkGuardedPriceFeed`) treats this feed as stale, so it
///      cannot serve as such a reference.
///
///      No clamp, no smoothing, no own state: the answer is the live mark times the live quote price. A zero mark
///      reverts `HyperCoreMarkPriceLib.HyperCoreMarkPriceZero(PERP_INDEX)` and a failed or empty read reverts
///      `HyperCoreLib.HyperCorePrecompileFailed(0x806)`; zero is never returned (a product that rounds down to zero
///      reverts `HyperCorePerpMarkPriceFeedZeroPrice`). Through `PriceOracleMiddlewareManager` such a revert surfaces
///      as `UnexpectedPriceResult`, and it stops every valuation that needs this asset's price.
///
///      The constructor reads no precompile and makes no external call on purpose: `forge script` migrations run
///      constructors in a local EVM where the HyperCore precompiles do not exist, so a read there would make the
///      deployment revert. As a consequence `SZ_DECIMALS` is not checked against the market's
///      `perpAssetInfo().szDecimals` (0x80A).
///
///      WARNING: a wrong `SZ_DECIMALS` shifts the price by a power of ten for each unit of error, and nothing on-chain
///      detects it (the gated pre-hooks compute the mark with their own `szDecimals`). After deployment and before
///      registering the feed as a price source, compare `latestRoundData()` (called as the middleware) with the
///      Hyperliquid API `markPx` of the market times the USDC/USD price and with the independent reference feed.
contract HyperCorePerpMarkPriceFeed is IPriceFeed {
    using SafeCast for uint256;

    /// @notice Read index of the perp market passed to the mark precompile (0x806).
    uint32 public immutable PERP_INDEX;

    /// @notice `szDecimals` of the perp market; fixes the raw price scale (`6 - szDecimals` decimals).
    uint8 public immutable SZ_DECIMALS;

    /// @notice EVM address of the market's quote asset (the dex collateral token); its USD price is read from the
    ///         calling middleware.
    address public immutable QUOTE_ASSET;

    /// @notice The quote asset address is zero.
    error HyperCorePerpMarkPriceFeedZeroQuoteAsset();

    /// @notice The USD price (mark times quote price) rounds down to zero.
    error HyperCorePerpMarkPriceFeedZeroPrice();

    /// @notice Fixes the market, its price scale and the quote asset; reads no precompile and calls nothing.
    /// @param perpIndex_ Read index of the perp market (not the CoreWriter action asset for HIP-3 markets).
    /// @param szDecimals_ The market's `perpAssetInfo().szDecimals`; at most `HyperCoreMarkPriceLib.MAX_SZ_DECIMALS`,
    ///        otherwise reverts `HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals`.
    /// @param quoteAsset_ EVM address of the quote asset of the market (USDC for the native dex); must not be zero.
    constructor(uint32 perpIndex_, uint8 szDecimals_, address quoteAsset_) {
        HyperCoreMarkPriceLib.validateSzDecimals(szDecimals_);
        if (quoteAsset_ == address(0)) {
            revert HyperCorePerpMarkPriceFeedZeroQuoteAsset();
        }
        QUOTE_ASSET = quoteAsset_;
        PERP_INDEX = perpIndex_;
        SZ_DECIMALS = szDecimals_;
    }

    /// @inheritdoc IPriceFeed
    function decimals() external pure override returns (uint8) {
        return HyperCoreMarkPriceLib.MARK_PRICE_DECIMALS;
    }

    /// @inheritdoc IPriceFeed
    /// @dev Returns `(0, markPriceWad * quotePrice / 10^quoteDecimals, 0, 0, 0)`, rounded down; reverts instead of
    ///      returning a zero price. `msg.sender` must be the price middleware (see the contract NatSpec).
    function latestRoundData()
        external
        view
        override
        returns (uint80 roundId, int256 price, uint256 startedAt, uint256 time, uint80 answeredInRound)
    {
        uint256 markWad = HyperCoreMarkPriceLib.markPriceWad(PERP_INDEX, SZ_DECIMALS);

        // msg.sender is PriceOracleMiddleware or PriceOracleMiddlewareManager
        (uint256 quotePrice, uint256 quoteDecimals) = IPriceOracleMiddleware(msg.sender).getAssetPrice(QUOTE_ASSET);
        if (quotePrice == 0) {
            revert Errors.UnsupportedQuoteCurrencyFromOracle();
        }

        uint256 usdPrice = Math.mulDiv(markWad, quotePrice, 10 ** quoteDecimals);
        if (usdPrice == 0) {
            revert HyperCorePerpMarkPriceFeedZeroPrice();
        }
        return (0, usdPrice.toInt256(), 0, 0, 0);
    }
}
