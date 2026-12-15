// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuseCommon.sol";
import {IHyperCorePendingSafeFuse} from "../../interfaces/IHyperCorePendingSafeFuse.sol";
import {HyperCoreLib} from "./lib/HyperCoreLib.sol";
import {HyperCoreAssetIdLib} from "./lib/HyperCoreAssetIdLib.sol";
import {HyperCoreSupportedDexLib} from "./lib/HyperCoreSupportedDexLib.sol";
import {HyperCoreSubstrateLib} from "./lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "./lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "./lib/HyperCoreHookWiringLib.sol";

import {HyperCoreOrderFuseEnterData} from "./HyperCoreOrderFuse.sol";

/// @title HyperCoreMultiMarketOrderFuse
/// @author IPOR Labs
/// @notice Places a perp limit order on HyperCore (CoreWriter action 1). Spot pairs are out of scope.
/// @dev Differs from `HyperCoreOrderFuse` in one rule: there is no HIP-3 single-market condition. Native and HIP-3
///      perp markets can be granted together, and the `PerpMarket` grants alone decide which assets may be traded
///      (substrates are decoded only up to the first match). Every other check is the same and runs in the same order.
///      The order admission is a COPY of `HyperCoreOrderFuse`, not a shared library: any change to one file must be
///      applied to the other, and `HyperCoreOrderAdmissionParityBase` guards the two against drifting apart.
///      Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables.
///      Orders always settle TIMING-style (IL-8527/IL-8543): no pending record, only a one-order-per-Core-L1-block
///      rate limit (`recordTimingOrder`). The legacy `Config{SettlementMode}` / `Config{WindowOrderSeconds}` keys
///      are ignored.
///
///      While a HyperCore transfer is pending (IL-9778) only a risk-reducing order passes: a reduce-only order against
///      a non-zero position (a buy against a short, a sell against a long). An order without `reduceOnly` is refused
///      with `HyperCoreActionPending` as before. `enter` is declared pending-safe through `isHyperCorePendingSafe`, so
///      the `HyperCorePendingSafeExecutor` forwards it in the window; the argument-level rule above is enforced here at
///      execution time. Outside the window the order admission is unchanged.
contract HyperCoreMultiMarketOrderFuse is IFuseCommon, IHyperCorePendingSafeFuse {
    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;

    /// @notice Emitted when entering the HyperCore order fuse
    event HyperCoreMultiMarketOrderFuseEnter(
        address version,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        uint128 cloid
    );

    /// @notice Thrown when the market ID passed to the constructor is zero
    error HyperCoreMultiMarketOrderFuseInvalidMarketId();

    /// @notice Thrown when the vault's HyperCore account does not exist yet
    error HyperCoreMultiMarketOrderFuseAccountNotActivated();

    /// @notice Thrown when the perp asset is not granted as a PerpMarket substrate
    error HyperCoreMultiMarketOrderFuseMarketNotGranted(uint32 asset);

    /// @notice Thrown when the action asset belongs to an unsupported perp dex.
    error HyperCoreMultiMarketOrderFuseUnsupportedPerpDex(uint32 dex);

    /// @notice Thrown when the action asset dex is not enabled by this market.
    error HyperCoreMultiMarketOrderFusePerpDexNotConfigured(uint32 dex);

    /// @notice Thrown when `tif` is not one of ALO/GTC/IOC
    error HyperCoreMultiMarketOrderFuseInvalidTif(uint8 tif);

    /// @notice Thrown when `cloid` is zero
    error HyperCoreMultiMarketOrderFuseCloidRequired();

    /// @notice Thrown when `sz` or `limitPx` is zero
    error HyperCoreMultiMarketOrderFuseZeroAmount();

    /// @notice Thrown when `sz` is not a multiple of the asset's lot size
    error HyperCoreMultiMarketOrderFuseInvalidLot(uint64 sz, uint64 lot);

    /// @notice Thrown when the order notional exceeds the granted cap. The admission price is `limitPx` for buys
    ///         and `max(limitPx, markPx)` for sells, because a sell's limit is only a price floor.
    error HyperCoreMultiMarketOrderFuseExceedsMaxNotional(uint256 notionalUsd6, uint88 maxNotionalUsd6);

    /// @notice Thrown when an order that increases the vault's absolute position in `asset` would leave it with a
    ///         notional above the granted `PerpPositionCap` (IL-8534). Notional is valued at the order's admission
    ///         price (see `HyperCoreMultiMarketOrderFuseExceedsMaxNotional`) and assumes a full fill.
    error HyperCoreMultiMarketOrderFusePositionCapExceeded(uint32 asset, uint256 positionNotionalUsd6, uint256 capUsd6);

    /// @notice Thrown when a sell order is admitted while the market's mark price reads zero (fail closed)
    error HyperCoreMultiMarketOrderFuseMarkPriceUnavailable(uint32 readIndex);

    /// @notice Thrown when the grant requires reduce-only but the order did not set it
    error HyperCoreMultiMarketOrderFuseReduceOnlyRequired();

    /// @notice Thrown when a reduce-only order is sent while a HyperCore transfer is pending and the vault holds no
    ///         position in `asset` (IL-9778)
    error HyperCoreMultiMarketOrderFusePendingReductionNoPosition(uint32 asset);

    /// @notice Thrown when a reduce-only order is sent while a HyperCore transfer is pending and it is on the side of
    ///         the vault's position in `asset` (a sell against a short or a buy against a long), so it cannot reduce
    ///         it (IL-9778). `szi` is the signed position size read from HyperCore (`szDecimals` units).
    error HyperCoreMultiMarketOrderFusePendingReductionWrongSide(uint32 asset, int64 szi, bool isBuy);

    /// @notice Constructor for HyperCoreMultiMarketOrderFuse
    /// @param marketId_ The Market ID associated with the Fuse
    constructor(uint256 marketId_) {
        if (marketId_ == 0) {
            revert HyperCoreMultiMarketOrderFuseInvalidMarketId();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Places a perp limit order on HyperCore
    /// @param data_ Enter data describing the order
    /// @dev @custom:revert HyperCorePreHooksNotWired When the order is not reduce-only and the six share-priced
    ///      selectors are not all wired to one HyperCoreCapitalFlowPreHook (IL-8529)
    /// @dev @custom:revert HyperCoreActionPending When the order is not reduce-only and a HyperCore transfer is pending
    /// @dev @custom:revert HyperCoreMultiMarketOrderFusePendingReductionNoPosition When the order is reduce-only, a
    ///      transfer is pending and the vault holds no position in the asset (IL-9778)
    /// @dev @custom:revert HyperCoreMultiMarketOrderFusePendingReductionWrongSide When the order is reduce-only, a
    ///      transfer is pending and the order is on the side of the position (IL-9778)
    function enter(HyperCoreOrderFuseEnterData memory data_) public {
        _validate(data_);

        HyperCorePendingLib.requireOrderRateLimit();

        bytes memory payload = HyperCoreLib.encodeLimitOrder(
            data_.asset,
            data_.isBuy,
            data_.limitPx,
            data_.sz,
            data_.reduceOnly,
            data_.tif,
            data_.cloid
        );
        HyperCoreLib.sendRawAction(payload);

        // Orders move no value across domains: no pending record, only the one-Core-block mini-gate.
        HyperCorePendingLib.recordTimingOrder();

        emit HyperCoreMultiMarketOrderFuseEnter(
            VERSION,
            data_.asset,
            data_.isBuy,
            data_.limitPx,
            data_.sz,
            data_.reduceOnly,
            data_.tif,
            data_.cloid
        );
    }

    /// @inheritdoc IHyperCorePendingSafeFuse
    /// @dev Returns `true` only for `enter`: in the window `enter` admits nothing but a reduce-only order against the
    ///      vault's position (see `_validate`), so it can only reduce exposure. Every other selector answers `false`.
    function isHyperCorePendingSafe(bytes4 selector_) external pure override returns (bool) {
        return selector_ == this.enter.selector;
    }

    /// @dev Runs all pre-send checks for `enter`.
    ///      Factored out of `enter` to keep its stack shallow (Solidity "stack too deep" without via-ir).
    ///
    ///      While a HyperCore transfer is pending (IL-9778): an order without `reduceOnly` reverts first, with
    ///      `HyperCoreActionPending`, as before. A reduce-only order goes through every other check below, which keep
    ///      their precedence, and then `_validatePendingReduction` requires a non-zero position on the opposite side.
    ///      The position read from the HyperCore precompile can be a few seconds old, so that check is only a filter
    ///      against obviously useless orders; the protection is the reduce-only semantics on the Core side, which never
    ///      lets a reduce-only order open or flip a position. Checked live on HyperEVM mainnet on 2026-12-03 (native
    ///      HYPE perp, test vault): Core rejected reduce-only orders without a position and on the position's side,
    ///      and trimmed a larger opposite reduce-only order to the position size, so no size cap is applied here.
    /// @dev @custom:revert HyperCorePreHooksNotWired When the order is not reduce-only and the CapitalFlow pre-hook
    ///      wiring check fails (IL-8529)
    function _validate(HyperCoreOrderFuseEnterData memory data_) internal view {
        if (!data_.reduceOnly) {
            HyperCorePendingLib.requireNotPendingAction();
        }

        if (!HyperCoreLib.coreUserExists(address(this))) {
            revert HyperCoreMultiMarketOrderFuseAccountNotActivated();
        }

        (bool granted, uint88 maxNotionalUsd6, bool reduceOnlyRequired) = HyperCoreSubstrateLib.getPerpMarket(
            MARKET_ID,
            data_.asset
        );
        if (!granted) {
            revert HyperCoreMultiMarketOrderFuseMarketNotGranted(data_.asset);
        }

        _validatePerpDex(data_.asset);

        if (
            data_.tif != HyperCoreLib.TIF_ALO && data_.tif != HyperCoreLib.TIF_GTC && data_.tif != HyperCoreLib.TIF_IOC
        ) {
            revert HyperCoreMultiMarketOrderFuseInvalidTif(data_.tif);
        }

        if (data_.cloid == 0) {
            revert HyperCoreMultiMarketOrderFuseCloidRequired();
        }

        if (data_.sz == 0 || data_.limitPx == 0) {
            revert HyperCoreMultiMarketOrderFuseZeroAmount();
        }

        _validateLotAndNotional(data_.asset, data_.isBuy, data_.sz, data_.limitPx, maxNotionalUsd6);

        if (reduceOnlyRequired && !data_.reduceOnly) {
            revert HyperCoreMultiMarketOrderFuseReduceOnlyRequired();
        }

        // IL-8529: opening risk requires the CapitalFlow wiring; reduce-only orders stay allowed (de-risking).
        if (!data_.reduceOnly) {
            HyperCoreHookWiringLib.requireCapitalFlowWired();
        }

        _validatePositionCap(data_);

        // IL-9778: in the pending window a reduce-only order must be against an existing position.
        if (data_.reduceOnly && HyperCorePendingLib.isActionPending()) {
            _validatePendingReduction(data_);
        }
    }

    /// @dev IL-9778 pending-window rule for reduce-only orders: the vault must hold a non-zero position in the asset
    ///      and the order must be on the opposite side (a buy against a short, a sell against a long). The position
    ///      is read like in `_validatePositionCap` (0x800 for native perps, 0x813 for HIP-3). No size rule: Core trims
    ///      a reduce-only order larger than the position to the position size (live check of 2026-12-03).
    function _validatePendingReduction(HyperCoreOrderFuseEnterData memory data_) internal view {
        uint32 readIndex = HyperCoreAssetIdLib.readIndexOf(data_.asset);
        int64 szi = HyperCoreAssetIdLib.isNativePerpAsset(data_.asset)
            ? HyperCoreLib.position(address(this), readIndex).szi
            : HyperCoreLib.position2(address(this), readIndex).szi;

        if (szi == 0) {
            revert HyperCoreMultiMarketOrderFusePendingReductionNoPosition(data_.asset);
        }
        if ((szi > 0) == data_.isBuy) {
            revert HyperCoreMultiMarketOrderFusePendingReductionWrongSide(data_.asset, szi, data_.isBuy);
        }
    }

    /// @dev IL-8534 aggregate position cap. A no-op when no `PerpPositionCap` is granted for the asset (only the
    ///      per-order cap applies). Otherwise assumes a full fill: post-order size is `szi + sz` (buy) or
    ///      `szi - sz` (sell), with `sz` converted from the 1e8 order scale to the position's `szDecimals` units.
    ///      An order that keeps or reduces |size| is always allowed, so de-risking is never blocked, even above the
    ///      cap. Resting GTC orders are invisible on-chain and are not counted.
    function _validatePositionCap(HyperCoreOrderFuseEnterData memory data_) internal view {
        (bool capSet, uint88 capUsd6) = HyperCoreSubstrateLib.getPerpPositionCap(MARKET_ID, data_.asset);
        if (!capSet) {
            return;
        }

        uint32 readIndex = HyperCoreAssetIdLib.readIndexOf(data_.asset);
        uint8 szDecimals = HyperCoreLib.perpAssetInfo(readIndex).szDecimals;
        int256 szi = HyperCoreAssetIdLib.isNativePerpAsset(data_.asset)
            ? HyperCoreLib.position(address(this), readIndex).szi
            : HyperCoreLib.position2(address(this), readIndex).szi;

        // `sz` is a multiple of the lot (checked earlier), so the division is exact.
        int256 delta = int256(uint256(data_.sz / HyperCoreLib.lotOf(szDecimals)));
        int256 post = data_.isBuy ? szi + delta : szi - delta;
        uint256 postAbs = post < 0 ? uint256(-post) : uint256(post);
        uint256 preAbs = szi < 0 ? uint256(-szi) : uint256(szi);
        if (postAbs <= preAbs) {
            return;
        }

        uint256 px1e8 = _admissionPx1e8(readIndex, data_.isBuy, data_.limitPx, szDecimals);
        uint256 size1e8 = postAbs * uint256(HyperCoreLib.lotOf(szDecimals));
        uint256 notionalUsd6 = (size1e8 * px1e8 + 1e10 - 1) / 1e10;
        if (notionalUsd6 > capUsd6) {
            revert HyperCoreMultiMarketOrderFusePositionCapExceeded(data_.asset, notionalUsd6, capUsd6);
        }
    }

    /// @dev Checks that the order's dex is supported and enabled by this market. Unlike `HyperCoreOrderFuse`, there is
    ///      no HIP-3 single-market rule: native and HIP-3 markets may be granted together.
    function _validatePerpDex(uint32 asset_) internal view {
        uint32 dex = HyperCoreAssetIdLib.perpDexOf(asset_);
        if (!HyperCoreSupportedDexLib.isSupportedPerpDex(dex)) {
            revert HyperCoreMultiMarketOrderFuseUnsupportedPerpDex(dex);
        }
        if (!HyperCoreSubstrateLib.isPerpDexConfigured(MARKET_ID, dex)) {
            revert HyperCoreMultiMarketOrderFusePerpDexNotConfigured(dex);
        }
    }

    /// @dev Split out to further reduce `_validate`'s stack usage. Sells are admitted at
    ///      `max(limitPx, markPx)`: a sell limit is a price floor, so a crossing sell fills at the (higher)
    ///      bid and `sz * limitPx` would understate the executable notional.
    function _validateLotAndNotional(
        uint32 asset_,
        bool isBuy_,
        uint64 sz_,
        uint64 limitPx_,
        uint88 maxNotionalUsd6_
    ) internal view {
        uint32 readIndex = HyperCoreAssetIdLib.readIndexOf(asset_);
        HyperCoreLib.PerpAssetInfo memory info = HyperCoreLib.perpAssetInfo(readIndex);
        uint64 lot = HyperCoreLib.lotOf(info.szDecimals);
        if (sz_ % lot != 0) {
            revert HyperCoreMultiMarketOrderFuseInvalidLot(sz_, lot);
        }

        uint256 notionalUsd6 = HyperCoreLib.orderNotionalUsd6(
            sz_,
            _admissionPx1e8(readIndex, isBuy_, limitPx_, info.szDecimals)
        );
        if (notionalUsd6 > maxNotionalUsd6_) {
            revert HyperCoreMultiMarketOrderFuseExceedsMaxNotional(notionalUsd6, maxNotionalUsd6_);
        }
    }

    /// @dev Price used for the notional cap. Buys: `limitPx` (a buy never fills above it). Sells: the greater
    ///      of `limitPx` and the current mark price in the same 1e8 scale; a zero mark price fails closed.
    function _admissionPx1e8(
        uint32 readIndex_,
        bool isBuy_,
        uint64 limitPx_,
        uint8 szDecimals_
    ) internal view returns (uint256) {
        if (isBuy_) {
            return limitPx_;
        }
        uint256 markPx1e8 = HyperCoreLib.markPx1e8(readIndex_, szDecimals_);
        if (markPx1e8 == 0) {
            revert HyperCoreMultiMarketOrderFuseMarkPriceUnavailable(readIndex_);
        }
        return markPx1e8 > limitPx_ ? markPx1e8 : uint256(limitPx_);
    }
}
