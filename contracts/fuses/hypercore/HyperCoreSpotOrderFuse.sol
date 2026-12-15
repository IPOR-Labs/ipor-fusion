// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuseCommon.sol";
import {IPriceOracleMiddleware} from "../../price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVaultLib} from "../../libraries/PlasmaVaultLib.sol";
import {HyperCoreLib} from "./lib/HyperCoreLib.sol";
import {HyperCoreAssetIdLib} from "./lib/HyperCoreAssetIdLib.sol";
import {HyperCoreSubstrateLib} from "./lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "./lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreSpotOrderMathLib} from "./lib/HyperCoreSpotOrderMathLib.sol";
import {HyperCorePendingLib} from "./lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "./lib/HyperCoreValuationLib.sol";
import {HyperCoreHookWiringLib} from "./lib/HyperCoreHookWiringLib.sol";

/// @dev Data structure for entering the HyperCore spot order fuse (CoreWriter action 1 on a spot pair, IOC only)
struct HyperCoreSpotOrderFuseEnterData {
    /// @notice Spot pair index, the same number as in the `SpotMarket` grant (HYPE/USDC: 107). The order asset is
    ///         `10000 + spotIndex`; the index must be below 90000 so that the asset stays below the HIP-3 range.
    uint32 spotIndex;
    /// @notice true buys the base token with USDC; false sells the base token for USDC
    bool isBuy;
    /// @notice Limit price, 1e8 times USDC per base token (CoreWriter scale)
    uint64 limitPx;
    /// @notice Order size, 1e8 times base tokens (CoreWriter scale); a multiple of the base token lot
    uint64 sz;
    /// @notice Client order id, must be non-zero
    uint128 cloid;
}

/// @title HyperCoreSpotOrderFuse
/// @author IPOR Labs
/// @notice Places an Immediate-Or-Cancel limit order on a granted, USDC-quoted HyperCore spot pair (CoreWriter
///         action 1): buys the pair's base token with the vault's Core USDC or sells it for USDC (IL-9771). The first
///         configured pair is HYPE/USDC (pair 107, order asset 10107, base token 150).
/// @dev Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables; the only writes
///      are the `HyperCorePendingLib` record and its one-order-per-Core-block field.
///
///      Units:
///      - `limitPx` and `sz` use the CoreWriter 1e8 scale: 1e8 times USDC per base token and 1e8 times base tokens.
///        The time in force is always IOC (3) and `reduceOnly` always false; neither is an input.
///      - The order notional and `SpotMarket.maxNotionalUsd6` are USDC amounts with 6 decimals.
///      - `SpotBalanceCap.capUsd6` is a USD value with 6 decimals, priced with the vault oracle USD price of the base
///        token (the price NAV uses), not converted to USDC.
///      - Core balances are in Core wei of the token (`TokenInfo.weiDecimals` decimals).
///
///      Admission, in this order; every refusal reverts before anything is sent to Core:
///      1. no open pending record, the vault's Core account exists, no order sent yet in this Core block (the
///         counter is shared with the perp order fuses, so a spot leg and a perp leg go in separate Core blocks);
///      2. the pair is granted (`SpotMarket`), its index is below 90000, the granted band is 1 to 500 bps, the granted
///         window is between 2 (`MIN_WINDOW_TRANSFER_SECONDS`) and 600 (`MAX_WINDOW_SECONDS`) seconds; Core's pair
///         info (0x80B) quotes the pair in USDC (token 0); the base token and USDC are granted as `SpotToken`;
///      3. non-zero `cloid`, `sz` and `limitPx`; `sz` is a multiple of the base token lot;
///      4. the reference price band: a buy limit is at most reference * (1 + bps), a sell limit at least
///         reference * (1 - bps). The reference price comes only from the vault price oracle (USD price of the base
///         token's granted EVM asset over the USD price of USDC's granted EVM asset); the fuse never reads the spot
///         book precompiles (0x808, 0x80E);
///      5. the notional is at most the granted cap: `sz * limitPx` for a buy, `sz * max(limitPx, reference)` for a
///         sell (a sell limit is only a price floor);
///      6. the free Core balance (`total - hold`) covers the order: USDC for a buy, the base token for a sell;
///      7. the six share-priced user flows are wired to one HyperCoreCapitalFlowPreHook, for buys and sells alike;
///      8. buys only: a `SpotBalanceCap` for the base token is granted and the value of the current total balance
///         plus the full order size does not exceed it. A cap of zero makes the pair sell-only. Sells never read the
///         cap, so a missing, malformed or duplicated cap never blocks a sell.
///
///      After the checks the fuse snapshots the live market value, sends the order, records the order in the current
///      Core block and opens a time-only pending record (`enqueue`: action id 1, no balance effect, window from the
///      `SpotMarket` grant). While the record is open the vault refuses user flows, ordinary `execute` and every
///      other HyperCore transfer, and the balance fuse reports the snapshotted value. The record settles once the
///      window has passed and a later Core block is observed; an IOC result cannot be read from the precompiles.
///
///      The fuse carries no pending-safe marker (IL-9778): it refuses while any pending record is open, on both sides,
///      and the HyperCore pending-safe executor refuses a batch that contains it. A spot sell raises the USDC
///      balance a deposit record waits for, and in a hedged strategy a spot sell is not a risk reduction.
///
///      Known limitations (details in the HyperCore README, spot orders section):
///      - The window is an operational assumption: an order filled after its window can settle a later deposit
///        early (the vault value then misses the amount in transit) or hold it until its timeout.
///      - The balance cap counts only the balance visible at order time. Buys filled after their window can exceed
///        it, and the overshoot grows with the number of such orders; the bot must confirm each fill first.
///      - A buy assumes Core holds exactly `sz * limitPx` USDC and charges the fee in the base token. The fee in the
///        base token and the drop of an unmatched IOC order were confirmed on HyperEVM mainnet on 2026-12-07; a buy
///        with free USDC exactly equal to `sz * limitPx` was not probed separately. The fee leaves base-token dust
///        below the lot.
///      - The fuse assumes the default Core account mode (separate spot and perp balances) and does not read it.
///      - The fuse does not police the consequences of granting or revoking substrates.
contract HyperCoreSpotOrderFuse is IFuseCommon {
    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;

    /// @notice Longest `SpotMarket` window accepted at order time, in seconds
    /// @dev A mistaken grant (for example milliseconds instead of seconds) would freeze deposits, withdrawals, ordinary
    ///      execute and updateMarketsBalances for the whole window, because an open pending record can be neither
    ///      shortened nor cleared. The bound is kept in this fuse; other HyperCore windows keep their own rules.
    uint32 public constant MAX_WINDOW_SECONDS = 600;

    /// @dev Pair indices at or above this bound would give an order asset of 100000 or more, which is the HIP-3 perp
    ///      asset range (`HyperCoreAssetIdLib.HIP3_ASSET_OFFSET`).
    uint32 internal constant SPOT_INDEX_LIMIT = HyperCoreAssetIdLib.HIP3_ASSET_OFFSET - HyperCoreLib.SPOT_ASSET_OFFSET;

    /// @dev Values resolved by the admission checks and reused by the later checks and by `enter`.
    struct SpotOrderContext {
        /// @dev CoreWriter order asset, `SPOT_ASSET_OFFSET + spotIndex`
        uint32 asset;
        /// @dev `SpotMarket` cap of one order's notional, USDC with 6 decimals
        uint88 maxNotionalUsd6;
        /// @dev `SpotMarket` band around the reference price, in bps (1 to 500 after the checks)
        uint16 maxDeviationBps;
        /// @dev `SpotMarket` window of the pending record, in seconds (between 2 and 600 after the checks)
        uint32 windowSeconds;
        /// @dev Core token index of the pair's base token (`SpotInfo.tokens[0]`)
        uint64 baseToken;
        /// @dev EVM asset of the base token's `SpotToken` grant: the oracle price key
        address baseEvmAsset;
        /// @dev EVM asset of USDC's `SpotToken(0)` grant: the oracle price key
        address usdcEvmAsset;
        /// @dev `TokenInfo.weiDecimals` of the base token
        uint8 baseWeiDecimals;
        /// @dev Vault oracle USD price of the base token
        uint256 basePrice;
        /// @dev Decimals of `basePrice`
        uint256 basePriceDecimals;
        /// @dev Reference price of the base token in USDC, 1e8 scale, rounded up
        uint256 referencePx1e8;
    }

    /// @notice Emitted when a spot order is sent to HyperCore
    /// @param version The address of the fuse version
    /// @param spotIndex Spot pair index
    /// @param asset CoreWriter order asset (`10000 + spotIndex`)
    /// @param isBuy true for a buy of the base token, false for a sell
    /// @param limitPx Limit price, 1e8 times USDC per base token
    /// @param sz Order size, 1e8 times base tokens
    /// @param cloid Client order id
    event HyperCoreSpotOrderFuseEnter(
        address version,
        uint32 spotIndex,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        uint128 cloid
    );

    /// @notice Thrown when the market ID passed to the constructor is zero
    error HyperCoreSpotOrderFuseInvalidMarketId();

    /// @notice Thrown when the vault's HyperCore account does not exist yet
    error HyperCoreSpotOrderFuseAccountNotActivated();

    /// @notice Thrown when the spot pair is not granted as a `SpotMarket` substrate
    error HyperCoreSpotOrderFuseMarketNotGranted(uint32 spotIndex);

    /// @notice Thrown when the pair index is 90000 or more, so `10000 + spotIndex` would reach the HIP-3 asset range
    error HyperCoreSpotOrderFuseInvalidSpotIndex(uint32 spotIndex);

    /// @notice Thrown when the granted band is zero or above `HyperCoreSpotSubstrateLib.MAX_DEVIATION_BPS_LIMIT` (500)
    error HyperCoreSpotOrderFuseInvalidPriceBand(uint16 bps);

    /// @notice Thrown when the granted window is not between 2 and 600 seconds (`MAX_WINDOW_SECONDS`)
    error HyperCoreSpotOrderFuseInvalidWindow(uint32 windowSeconds);

    /// @notice Thrown when Core's pair info quotes the pair in a token other than USDC (token 0)
    error HyperCoreSpotOrderFuseQuoteNotUsdc(uint32 spotIndex, uint64 quoteToken);

    /// @notice Thrown when the pair's base token is not granted as a `SpotToken` substrate
    error HyperCoreSpotOrderFuseBaseTokenNotGranted(uint64 baseToken);

    /// @notice Thrown when USDC (token 0) is not granted as a `SpotToken` substrate
    error HyperCoreSpotOrderFuseUsdcNotGranted();

    /// @notice Thrown when `cloid` is zero
    error HyperCoreSpotOrderFuseCloidRequired();

    /// @notice Thrown when `sz` or `limitPx` is zero
    error HyperCoreSpotOrderFuseZeroAmount();

    /// @notice Thrown when `sz` is not a multiple of the base token's lot (`10^(8 - szDecimals)`)
    error HyperCoreSpotOrderFuseInvalidLot(uint64 sz, uint64 lot);

    /// @notice Thrown when the vault price oracle returns a zero price for `asset` (the EVM asset of the base token's
    ///         or of USDC's `SpotToken` grant). A reverting oracle read bubbles up unchanged.
    error HyperCoreSpotOrderFuseReferencePriceUnavailable(address asset);

    /// @notice Thrown when the limit price is outside the band: above `reference * (1 + bps)` for a buy or below
    ///         `reference * (1 - bps)` for a sell. `referencePx1e8` is the reference price in USDC, 1e8 scale,
    ///         rounded up; the check itself is exact.
    error HyperCoreSpotOrderFusePriceOutsideBand(bool isBuy, uint64 limitPx, uint256 referencePx1e8, uint16 bps);

    /// @notice Thrown when the order notional (USDC, 6 decimals, rounded up) exceeds the `SpotMarket` cap. The price
    ///         is `limitPx` for a buy and `max(limitPx, referencePx1e8)` for a sell, because a sell limit is only a
    ///         price floor.
    error HyperCoreSpotOrderFuseExceedsMaxNotional(uint256 notionalUsd6, uint88 maxNotionalUsd6);

    /// @notice Thrown when the free Core balance (`total - hold`, Core wei) of `tokenIndex` is below what the order
    ///         needs: `sz * limitPx` USDC for a buy, `sz` base tokens for a sell (both rounded up)
    error HyperCoreSpotOrderFuseInsufficientBalance(uint64 tokenIndex, uint256 available, uint256 required);

    /// @notice Thrown when a buy is sent and no `SpotBalanceCap` is granted for the base token (the cap is mandatory)
    error HyperCoreSpotOrderFuseBalanceCapNotGranted(uint64 baseToken);

    /// @notice Thrown when the USD value (6 decimals, rounded up) of the base token's total Core balance plus the full
    ///         order size exceeds the granted `SpotBalanceCap`; with a cap of zero every buy is refused
    error HyperCoreSpotOrderFuseBalanceCapExceeded(uint64 baseToken, uint256 valueUsd6, uint128 capUsd6);

    /// @notice Constructor for HyperCoreSpotOrderFuse
    /// @param marketId_ The Market ID associated with the Fuse
    constructor(uint256 marketId_) {
        if (marketId_ == 0) {
            revert HyperCoreSpotOrderFuseInvalidMarketId();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Places an IOC limit order on a granted USDC-quoted spot pair and opens the pending window
    /// @param data_ Enter data describing the order (pair index, side, limit price and size in the 1e8 scale, cloid)
    /// @custom:revert HyperCoreActionPending When any HyperCore pending record is open
    /// @custom:revert HyperCoreSpotOrderFuseAccountNotActivated When the vault has no HyperCore account yet
    /// @custom:revert HyperCoreOrderRateLimited When an order was already sent in the current Core block
    /// @custom:revert HyperCoreSpotOrderFuseMarketNotGranted When the pair has no `SpotMarket` grant
    /// @custom:revert HyperCoreSpotSubstrateInvalid When a spot substrate word is malformed
    /// @custom:revert HyperCoreSpotSubstrateDuplicate When the pair (or, for a buy, the base token cap) is granted twice
    /// @custom:revert HyperCoreSpotOrderFuseInvalidSpotIndex When the pair index is 90000 or more
    /// @custom:revert HyperCoreSpotOrderFuseInvalidPriceBand When the granted band is 0 or above 500 bps
    /// @custom:revert HyperCoreSpotOrderFuseInvalidWindow When the granted window is not between 2 and 600 seconds
    /// @custom:revert HyperCorePrecompileFailed When a Core read (0x80B, 0x80C, 0x801, 0x809, 0x810) fails
    /// @custom:revert HyperCoreSpotOrderFuseQuoteNotUsdc When the pair is not quoted in USDC
    /// @custom:revert HyperCoreSpotOrderFuseBaseTokenNotGranted When the base token has no `SpotToken` grant
    /// @custom:revert HyperCoreSpotOrderFuseUsdcNotGranted When USDC has no `SpotToken` grant
    /// @custom:revert HyperCoreSpotOrderFuseCloidRequired When `cloid` is zero
    /// @custom:revert HyperCoreSpotOrderFuseZeroAmount When `sz` or `limitPx` is zero
    /// @custom:revert HyperCoreSpotOrderFuseInvalidLot When `sz` is not a multiple of the base token lot
    /// @custom:revert HyperCoreSpotOrderFuseReferencePriceUnavailable When an oracle price of the base token or USDC
    ///      is zero
    /// @custom:revert HyperCoreSpotOrderMathDecimalsOutOfRange When oracle or Core decimals are above 36
    /// @custom:revert HyperCoreSpotOrderMathOverflow When the reference price or the cap value does not fit in uint256
    /// @custom:revert HyperCoreSpotOrderFusePriceOutsideBand When the limit price is outside the band
    /// @custom:revert HyperCoreSpotOrderFuseExceedsMaxNotional When the notional exceeds the `SpotMarket` cap
    /// @custom:revert HyperCoreSpotOrderFuseInsufficientBalance When the free Core balance does not cover the order
    /// @custom:revert HyperCorePreHooksNotWired When the six share-priced selectors are not all wired to one
    ///      HyperCoreCapitalFlowPreHook (buys and sells, IL-8529)
    /// @custom:revert HyperCoreSpotOrderFuseBalanceCapNotGranted When a buy has no `SpotBalanceCap` grant
    /// @custom:revert HyperCoreSpotOrderFuseBalanceCapExceeded When a buy would take the base balance above the cap
    /// @custom:revert HyperCoreNavJumpExceeded When the live market value trips the NAV jump breaker (with the other
    ///      errors of `HyperCoreValuationLib.liveValueWad`)
    function enter(HyperCoreSpotOrderFuseEnterData memory data_) public {
        SpotOrderContext memory context = _validate(data_);

        uint256 cachedValueWad = HyperCoreValuationLib.liveValueWad(MARKET_ID);

        bytes memory payload = HyperCoreLib.encodeLimitOrder(
            context.asset,
            data_.isBuy,
            data_.limitPx,
            data_.sz,
            false,
            HyperCoreLib.TIF_IOC,
            data_.cloid
        );
        HyperCoreLib.sendRawAction(payload);

        // Shared with the perp order fuses: at most one order per Core block.
        HyperCorePendingLib.recordTimingOrder();

        // Time-only record: a fill changes the same spot balances a deposit record waits for, so nothing else may run
        // until the window has passed and a later Core block is observed.
        HyperCorePendingLib.enqueue(
            cachedValueWad,
            context.windowSeconds,
            HyperCoreLib.ACTION_LIMIT_ORDER,
            keccak256(payload)
        );

        emit HyperCoreSpotOrderFuseEnter(
            VERSION,
            data_.spotIndex,
            context.asset,
            data_.isBuy,
            data_.limitPx,
            data_.sz,
            data_.cloid
        );
    }

    /// @dev Runs the eight admission checks in the documented order. Split into helpers that share one memory
    ///      context to keep the stack shallow (no via-ir).
    function _validate(
        HyperCoreSpotOrderFuseEnterData memory data_
    ) internal view returns (SpotOrderContext memory context) {
        // 1. No open record (both sides, no reduce-only exception), an activated account, one order per Core block.
        HyperCorePendingLib.requireNotPendingAction();
        if (!HyperCoreLib.coreUserExists(address(this))) {
            revert HyperCoreSpotOrderFuseAccountNotActivated();
        }
        HyperCorePendingLib.requireOrderRateLimit();

        // 2. Pair grant and its value ranges, USDC quote, base token and USDC grants.
        context = _resolvePair(data_.spotIndex);

        // 3. Order fields and the base token lot.
        _validateOrderFields(data_, context);

        // 4. Reference price band.
        _validateBand(data_, context);

        // 5. Notional cap.
        _validateNotional(data_, context);

        // 6. Free balance of the token the order spends.
        _validateFreeBalance(data_, context);

        // 7. Hook wiring, for buys and sells.
        HyperCoreHookWiringLib.requireCapitalFlowWired();

        // 8. Mandatory balance cap, buys only.
        if (data_.isBuy) {
            _validateBalanceCap(data_, context);
        }
    }

    /// @dev Check 2. `SpotMarket` value ranges are checked here because granting validates nothing. The pair
    ///      info name is not a stable identifier and is never used; only the two token indices are.
    function _resolvePair(uint32 spotIndex_) internal view returns (SpotOrderContext memory context) {
        bool granted;
        (granted, context.maxNotionalUsd6, context.maxDeviationBps, context.windowSeconds) = HyperCoreSpotSubstrateLib
            .getSpotMarket(MARKET_ID, spotIndex_);
        if (!granted) {
            revert HyperCoreSpotOrderFuseMarketNotGranted(spotIndex_);
        }
        if (spotIndex_ >= SPOT_INDEX_LIMIT) {
            revert HyperCoreSpotOrderFuseInvalidSpotIndex(spotIndex_);
        }
        if (
            context.maxDeviationBps == 0 || context.maxDeviationBps > HyperCoreSpotSubstrateLib.MAX_DEVIATION_BPS_LIMIT
        ) {
            revert HyperCoreSpotOrderFuseInvalidPriceBand(context.maxDeviationBps);
        }
        if (
            context.windowSeconds < HyperCorePendingLib.MIN_WINDOW_TRANSFER_SECONDS ||
            context.windowSeconds > MAX_WINDOW_SECONDS
        ) {
            revert HyperCoreSpotOrderFuseInvalidWindow(context.windowSeconds);
        }
        // Cannot overflow: `spotIndex_` is below `SPOT_INDEX_LIMIT`.
        context.asset = HyperCoreLib.SPOT_ASSET_OFFSET + spotIndex_;

        HyperCoreLib.SpotInfo memory pair = HyperCoreLib.spotInfo(spotIndex_);
        if (pair.tokens[1] != HyperCoreLib.USDC_TOKEN) {
            revert HyperCoreSpotOrderFuseQuoteNotUsdc(spotIndex_, pair.tokens[1]);
        }
        context.baseToken = pair.tokens[0];

        bool baseGranted;
        (baseGranted, context.baseEvmAsset) = HyperCoreSubstrateLib.getSpotToken(MARKET_ID, context.baseToken);
        if (!baseGranted) {
            revert HyperCoreSpotOrderFuseBaseTokenNotGranted(context.baseToken);
        }

        bool usdcGranted;
        (usdcGranted, context.usdcEvmAsset) = HyperCoreSubstrateLib.getSpotToken(MARKET_ID, HyperCoreLib.USDC_TOKEN);
        if (!usdcGranted) {
            revert HyperCoreSpotOrderFuseUsdcNotGranted();
        }
    }

    /// @dev Check 3. Also stores the base token's `weiDecimals` for checks 6 and 8.
    function _validateOrderFields(
        HyperCoreSpotOrderFuseEnterData memory data_,
        SpotOrderContext memory context_
    ) internal view {
        if (data_.cloid == 0) {
            revert HyperCoreSpotOrderFuseCloidRequired();
        }
        if (data_.sz == 0 || data_.limitPx == 0) {
            revert HyperCoreSpotOrderFuseZeroAmount();
        }
        HyperCoreLib.TokenInfo memory baseInfo = HyperCoreLib.tokenInfo(context_.baseToken);
        uint64 lot = HyperCoreLib.lotOf(baseInfo.szDecimals);
        if (data_.sz % lot != 0) {
            revert HyperCoreSpotOrderFuseInvalidLot(data_.sz, lot);
        }
        context_.baseWeiDecimals = baseInfo.weiDecimals;
    }

    /// @dev Check 4. Both oracle prices are checked for zero here, before the math library, so a zero price
    ///      surfaces as this fuse's error and not as the library's. The band comparison is exact; the rounded-up
    ///      reference price is kept for the error data and for the sell notional (check 5).
    function _validateBand(
        HyperCoreSpotOrderFuseEnterData memory data_,
        SpotOrderContext memory context_
    ) internal view {
        IPriceOracleMiddleware oracle = IPriceOracleMiddleware(PlasmaVaultLib.getPriceOracleMiddleware());
        (context_.basePrice, context_.basePriceDecimals) = oracle.getAssetPrice(context_.baseEvmAsset);
        if (context_.basePrice == 0) {
            revert HyperCoreSpotOrderFuseReferencePriceUnavailable(context_.baseEvmAsset);
        }
        (uint256 usdcPrice, uint256 usdcPriceDecimals) = oracle.getAssetPrice(context_.usdcEvmAsset);
        if (usdcPrice == 0) {
            revert HyperCoreSpotOrderFuseReferencePriceUnavailable(context_.usdcEvmAsset);
        }

        context_.referencePx1e8 = HyperCoreSpotOrderMathLib.referencePx1e8Ceil(
            context_.basePrice,
            context_.basePriceDecimals,
            usdcPrice,
            usdcPriceDecimals
        );

        bool withinBand = data_.isBuy
            ? HyperCoreSpotOrderMathLib.isBuyWithinBand(
                data_.limitPx,
                context_.basePrice,
                context_.basePriceDecimals,
                usdcPrice,
                usdcPriceDecimals,
                context_.maxDeviationBps
            )
            : HyperCoreSpotOrderMathLib.isSellWithinBand(
                data_.limitPx,
                context_.basePrice,
                context_.basePriceDecimals,
                usdcPrice,
                usdcPriceDecimals,
                context_.maxDeviationBps
            );
        if (!withinBand) {
            revert HyperCoreSpotOrderFusePriceOutsideBand(
                data_.isBuy,
                data_.limitPx,
                context_.referencePx1e8,
                context_.maxDeviationBps
            );
        }
    }

    /// @dev Check 5. `orderNotionalUsd6` multiplies with checked arithmetic, and it cannot overflow here: a buy uses
    ///      `limitPx < 2^64`; a sell passed the exact band floor with at most 500 bps (checks 2 and 4), so the exact
    ///      reference price is at most `limitPx * 10_000 / 9_500` and its ceiling is below `2^65`. Hence
    ///      `sz * price < 2^64 * 2^65`.
    function _validateNotional(
        HyperCoreSpotOrderFuseEnterData memory data_,
        SpotOrderContext memory context_
    ) internal pure {
        uint256 admissionPx1e8 = data_.isBuy || uint256(data_.limitPx) >= context_.referencePx1e8
            ? uint256(data_.limitPx)
            : context_.referencePx1e8;
        uint256 notionalUsd6 = HyperCoreLib.orderNotionalUsd6(data_.sz, admissionPx1e8);
        if (notionalUsd6 > context_.maxNotionalUsd6) {
            revert HyperCoreSpotOrderFuseExceedsMaxNotional(notionalUsd6, context_.maxNotionalUsd6);
        }
    }

    /// @dev Check 6. A buy needs `sz * limitPx` USDC (rounded up): it assumes Core holds exactly that amount for an IOC
    ///      buy and takes the trading fee in the base token, which the vendored simulator models and a mainnet check
    ///      on 2026-12-07 confirmed (a buy with free USDC exactly equal to `sz * limitPx` was not probed separately).
    ///      A sell needs `sz` base tokens (rounded up). A `hold`
    ///      above `total` reads as no free balance.
    function _validateFreeBalance(
        HyperCoreSpotOrderFuseEnterData memory data_,
        SpotOrderContext memory context_
    ) internal view {
        uint64 tokenIndex;
        uint256 required;
        if (data_.isBuy) {
            tokenIndex = HyperCoreLib.USDC_TOKEN;
            required = HyperCoreSpotOrderMathLib.quoteWeiRequired(
                data_.sz,
                data_.limitPx,
                HyperCoreLib.tokenInfo(HyperCoreLib.USDC_TOKEN).weiDecimals
            );
        } else {
            tokenIndex = context_.baseToken;
            required = HyperCoreSpotOrderMathLib.baseWeiOf(data_.sz, context_.baseWeiDecimals);
        }
        HyperCoreLib.SpotBalance memory balance = HyperCoreLib.spotBalance(address(this), tokenIndex);
        uint256 available = balance.total > balance.hold ? uint256(balance.total - balance.hold) : 0;
        if (available < required) {
            revert HyperCoreSpotOrderFuseInsufficientBalance(tokenIndex, available, required);
        }
    }

    /// @dev Check 8, buys only. Values the base token's total Core balance (including `hold`)
    ///      plus the full order size, rounded up, with the vault oracle USD price of the base token, the price NAV
    ///      uses. The fee is not deducted from the size (conservative). Only the balance visible at order time
    ///      counts, so fills that land after their window are not seen (see the contract-level limitations).
    function _validateBalanceCap(
        HyperCoreSpotOrderFuseEnterData memory data_,
        SpotOrderContext memory context_
    ) internal view {
        (bool capSet, uint128 capUsd6) = HyperCoreSpotSubstrateLib.getSpotBalanceCap(MARKET_ID, context_.baseToken);
        if (!capSet) {
            revert HyperCoreSpotOrderFuseBalanceCapNotGranted(context_.baseToken);
        }
        uint256 balanceAfterWei = uint256(HyperCoreLib.spotBalance(address(this), context_.baseToken).total) +
            HyperCoreSpotOrderMathLib.baseWeiOf(data_.sz, context_.baseWeiDecimals);
        uint256 valueUsd6 = HyperCoreSpotOrderMathLib.valueUsd6Ceil(
            balanceAfterWei,
            context_.baseWeiDecimals,
            context_.basePrice,
            context_.basePriceDecimals
        );
        if (valueUsd6 > capUsd6) {
            revert HyperCoreSpotOrderFuseBalanceCapExceeded(context_.baseToken, valueUsd6, capUsd6);
        }
    }
}
