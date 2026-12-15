// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IPriceFeed} from "../../../price_oracle/price_feed/IPriceFeed.sol";
import {HyperCoreMarkPriceLib} from "../../../fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";

/// @title HyperCoreReferencePriceGateLib
/// @notice Reference price gate of the gated HyperCore capital-flow pre-hooks (`HyperCoreCapitalFlowGatedPreHook` and
///         `HyperCoreCapitalFlowFullRefreshGatedPreHook`, IL-9777): a share-priced flow reverts while the live HyperCore
///         mark price of one perp market deviates from an external reference price feed beyond a configured band, or
///         while the reference answer is invalid, too old or from the future. `validateConfig` checks the parameters
///         once, in the hook constructor; `enforce` runs on every gated flow.
/// @dev Where it runs. The gated hooks call `enforce` only on the six share-priced flows (deposit, depositWithPermit,
///      mint, withdraw, redeem, redeemFromRequest): after `HyperCoreCapitalFlowGatesLib.enforcePricingGates()` and
///      before the market refresh. `execute` and `updateMarketsBalances` never run it, so the manager can still
///      de-risk (for example with reduce-only orders) while the gate holds flows. It is a fifth gate on top of gates
///      1-4 of `HyperCoreCapitalFlowGatesLib`, which stay unchanged and run first: with an open position on the
///      market, a mark that deviates from the Core oracle beyond `MaxMarkOracleDeviationBps`, or a zero mark, reverts
///      there with `HyperCoreMarkOracleDeviation` before this gate is reached.
///
///      What it compares. The mark side is `HyperCoreMarkPriceLib.markPriceWad`, the live mark quoted in the dex
///      collateral token (USDC for the supported dexes). The reference side is a USD feed, so the two sides are in
///      different units: since audit fix C-001 `HyperCorePerpMarkPriceFeed` reports USD (the mark times the
///      middleware's USDC price), which means the gate no longer checks exactly the number that feed reports; the
///      two differ by the USDC/USD price. This is known behaviour, decided by Pete (D-027): a USDC depeg larger
///      than `maxDeviationBps` makes the gate revert every gated capital flow (deposit, mint, withdraw, redeem and
///      the other gated flows) until the peg returns or the hook is re-wired, while the vault's valuation itself
///      stays correct. The reference side is the feed answer normalised to
///      18 decimals with the feed decimals stored at hook creation: `referencePriceWad = answer *
///      10^(18 - referenceFeedDecimals)`, an exact multiplication because the decimals are at most 18. The deviation is
///      relative to the reference: the flow reverts when
///      `|markPriceWad - referencePriceWad| * 10_000 > maxDeviationBps * referencePriceWad`; equality passes.
///      Age: the flow reverts when `block.timestamp - updatedAt > maxAge`; equality passes. An answer with
///      `updatedAt == 0` (a feed without a timestamp, such as a fixed price feed or `HyperCorePerpMarkPriceFeed`
///      itself) is always too old, whatever `block.timestamp` is.
///
///      Check order of `enforce` (fixed, pinned by tests):
///      1. reference read - a low-level `staticcall` of `latestRoundData()`: a revert, an address without code or
///         fewer than 160 bytes of return data revert `HyperCoreReferenceFeedCallFailed`;
///      2. answer - zero, negative or above `type(uint128).max` reverts `HyperCoreReferencePriceInvalid`;
///      3. future timestamp - `updatedAt > block.timestamp` reverts `HyperCoreReferencePriceFromFuture`;
///      4. age - `updatedAt == 0` or older than `maxAge` reverts `HyperCoreReferencePriceStale`;
///      5. mark read - a failed or empty 0x806 read reverts `HyperCoreLib.HyperCorePrecompileFailed`, a zero mark
///         reverts `HyperCoreMarkPriceLib.HyperCoreMarkPriceZero`;
///      6. band - a deviation above `maxDeviationBps` reverts `HyperCoreReferencePriceDeviation`.
///      The reference goes first because its failure is the more common operational state and must surface under
///      its own error. The gate does not depend on whether the vault has a Core account or an open position.
///
///      Creation. `validateConfig` requires a non-zero reference feed with code, `decimals()` of at most 18, a
///      positive answer (at most `type(uint128).max`) with a non-zero timestamp at creation, `szDecimals` of at most 8, `maxDeviationBps` in
///      [1, 2000] and `maxAge` in [60 s, 7 days]. Only `updatedAt == 0` is rejected at creation (`HyperCoreReferencePriceStale`,
///      C-004), because such a feed, for example `HyperCorePerpMarkPriceFeed` itself, would deploy cleanly and then
///      revert every gated flow as stale until the hook is replaced. The answer age is otherwise NOT checked at
///      creation: whether a hook can be created would otherwise depend on when the feed last updated. The hook stores the returned decimals; if the
///      feed later changes its decimals, the normalised reference moves by a power of ten, the band fails and flows
///      stop (fail-closed; the fix is a new hook). No HyperCore precompile is read at creation.
///
///      Trust. This library does not judge whether the reference feed is reliable or independent of HyperCore;
///      passing `validateConfig` proves only the bounds above. A wrong or malicious feed can stop the flows of a vault
///      that wires the hook, and it can also switch the protection off by always returning a fresh answer equal to the
///      mark. The protection is worth exactly as much as the reference feed of the hook instance, so whoever wires the
///      hook checks that feed first. The read has no gas limit (the hook creator picks the feed, the atomist picks the
///      hook) and no L2 sequencer check.
///
///      Internal functions only: the code is inlined into the calling hook, which runs in the vault context.
library HyperCoreReferencePriceGateLib {
    /// @notice Lowest accepted `maxDeviationBps`.
    uint256 internal constant MIN_DEVIATION_BPS = 1;
    /// @notice Highest accepted `maxDeviationBps` (20%).
    uint256 internal constant MAX_DEVIATION_BPS_LIMIT = 2000;
    /// @notice Lowest accepted `maxAge`, in seconds.
    uint256 internal constant MIN_MAX_AGE = 60;
    /// @notice Highest accepted `maxAge`, in seconds; the bound of `ChainlinkGuardedPriceFeed.MAX_STALE_PERIOD_LIMIT`.
    uint256 internal constant MAX_MAX_AGE = 7 days;
    /// @notice Highest accepted reference feed `decimals()`; the reference is normalised to 18 decimals by an exact
    ///         multiplication.
    uint8 internal constant MAX_REFERENCE_FEED_DECIMALS = 18;

    /// @dev Basis points in 100%.
    uint256 private constant BPS_DENOMINATOR = 10_000;
    /// @dev Five ABI words returned by `latestRoundData()`.
    uint256 private constant LATEST_ROUND_DATA_LENGTH = 160;
    /// @dev One ABI word returned by `decimals()`.
    uint256 private constant DECIMALS_LENGTH = 32;
    /// @dev Highest accepted reference answer; keeps the band arithmetic free of overflow.
    int256 private constant MAX_REFERENCE_ANSWER = int256(uint256(type(uint128).max));

    /// @notice The reference feed address is zero.
    error HyperCoreReferenceGateZeroFeed();
    /// @notice The reference feed address has no code.
    error HyperCoreReferenceGateFeedWithoutCode(address feed);
    /// @notice The reference feed `decimals()` exceeds `MAX_REFERENCE_FEED_DECIMALS`.
    error HyperCoreReferenceGateInvalidFeedDecimals(uint256 feedDecimals);
    /// @notice `maxDeviationBps` is outside [`MIN_DEVIATION_BPS`, `MAX_DEVIATION_BPS_LIMIT`].
    error HyperCoreReferenceGateInvalidMaxDeviationBps(uint256 maxDeviationBps);
    /// @notice `maxAge` is outside [`MIN_MAX_AGE`, `MAX_MAX_AGE`].
    error HyperCoreReferenceGateInvalidMaxAge(uint256 maxAge);

    /// @notice A call to the reference feed reverted, hit an address without code or returned too little data.
    error HyperCoreReferenceFeedCallFailed(address feed);
    /// @notice The reference answer is zero, negative or above `type(uint128).max`.
    error HyperCoreReferencePriceInvalid(int256 answer);
    /// @notice The reference answer is timestamped after the current block.
    error HyperCoreReferencePriceFromFuture(uint256 updatedAt, uint256 blockTimestamp);
    /// @notice The reference answer has no timestamp (`updatedAt == 0`) or is older than `maxAge`.
    error HyperCoreReferencePriceStale(uint256 updatedAt, uint256 blockTimestamp, uint256 maxAge);
    /// @notice The mark price of `perpIndex` deviates from the reference price by more than `maxDeviationBps`.
    error HyperCoreReferencePriceDeviation(
        uint32 perpIndex,
        uint256 markPriceWad,
        uint256 referencePriceWad,
        uint256 maxDeviationBps
    );

    /// @notice Validates the gate parameters of a hook instance and returns the reference feed decimals to store.
    /// @dev Called from the hook constructor, so a hook deployed without the factory has the same guarantees.
    ///      Order: zero feed, feed without code, `szDecimals`, `maxDeviationBps`, `maxAge`, `decimals()` read,
    ///      `latestRoundData()` read, answer, timestamp. Only a zero timestamp is rejected, the answer age is not
    ///      checked (see the library NatSpec); no HyperCore precompile is read. A failed `decimals()` or
    ///      `latestRoundData()` call reverts `HyperCoreReferenceFeedCallFailed`; a zero, negative or oversized answer
    ///      reverts `HyperCoreReferencePriceInvalid`; `updatedAt == 0` reverts `HyperCoreReferencePriceStale`.
    /// @param referenceFeed_ Reference price feed (`IPriceFeed` / Chainlink `AggregatorV3Interface` shape).
    /// @param szDecimals_ The market's `szDecimals`, at most `HyperCoreMarkPriceLib.MAX_SZ_DECIMALS`.
    /// @param maxDeviationBps_ Band, in basis points of the reference price, in [1, 2000].
    /// @param maxAge_ Maximum answer age, in seconds, in [60, 7 days]; reported in the stale error for a zero timestamp.
    /// @return referenceFeedDecimals The feed `decimals()`, at most 18, to be stored as an immutable of the hook.
    function validateConfig(
        address referenceFeed_,
        uint8 szDecimals_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) internal view returns (uint8 referenceFeedDecimals) {
        if (referenceFeed_ == address(0)) {
            revert HyperCoreReferenceGateZeroFeed();
        }
        if (referenceFeed_.code.length == 0) {
            revert HyperCoreReferenceGateFeedWithoutCode(referenceFeed_);
        }
        HyperCoreMarkPriceLib.validateSzDecimals(szDecimals_);
        if (maxDeviationBps_ < MIN_DEVIATION_BPS || maxDeviationBps_ > MAX_DEVIATION_BPS_LIMIT) {
            revert HyperCoreReferenceGateInvalidMaxDeviationBps(maxDeviationBps_);
        }
        if (maxAge_ < MIN_MAX_AGE || maxAge_ > MAX_MAX_AGE) {
            revert HyperCoreReferenceGateInvalidMaxAge(maxAge_);
        }

        // solhint-disable-next-line avoid-low-level-calls
        (bool success, bytes memory data) = referenceFeed_.staticcall(abi.encodeCall(IPriceFeed.decimals, ()));
        if (!success || data.length < DECIMALS_LENGTH) {
            revert HyperCoreReferenceFeedCallFailed(referenceFeed_);
        }
        uint256 feedDecimals = abi.decode(data, (uint256));
        if (feedDecimals > MAX_REFERENCE_FEED_DECIMALS) {
            revert HyperCoreReferenceGateInvalidFeedDecimals(feedDecimals);
        }

        (int256 answer, uint256 updatedAt) = _readReference(referenceFeed_);
        _requireValidAnswer(answer);
        // A feed without a timestamp is always stale in `enforce`, so a hook on it could never pass a gated flow.
        if (updatedAt == 0) {
            revert HyperCoreReferencePriceStale(0, block.timestamp, maxAge_);
        }

        referenceFeedDecimals = uint8(feedDecimals);
    }

    /// @notice Reverts unless the reference answer is valid, not from the future, fresh, and the live mark price of
    ///         `perpIndex_` is within `maxDeviationBps_` of it.
    /// @dev Checks in the fixed order of the library NatSpec: reference read, answer range, future timestamp, age,
    ///      mark read, band. Equality passes on both edges (age equal to `maxAge_`, deviation equal to the band).
    ///      Expects parameters that passed `validateConfig` (the hook stores them as immutables); it does not
    ///      re-validate them.
    /// @param perpIndex_ Read index of the perp market (not the CoreWriter action asset for HIP-3 markets).
    /// @param szDecimals_ The market's `szDecimals`.
    /// @param referenceFeed_ Reference price feed.
    /// @param referenceFeedDecimals_ Reference feed decimals returned by `validateConfig`.
    /// @param maxDeviationBps_ Band, in basis points of the reference price.
    /// @param maxAge_ Maximum answer age, in seconds.
    function enforce(
        uint32 perpIndex_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint8 referenceFeedDecimals_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) internal view {
        (int256 answer, uint256 updatedAt) = _readReference(referenceFeed_);
        _requireValidAnswer(answer);
        if (updatedAt > block.timestamp) {
            revert HyperCoreReferencePriceFromFuture(updatedAt, block.timestamp);
        }
        if (updatedAt == 0 || block.timestamp - updatedAt > maxAge_) {
            revert HyperCoreReferencePriceStale(updatedAt, block.timestamp, maxAge_);
        }

        uint256 markPriceWad = HyperCoreMarkPriceLib.markPriceWad(perpIndex_, szDecimals_);
        uint256 referencePriceWad = uint256(answer) *
            (uint256(10) ** (HyperCoreMarkPriceLib.MARK_PRICE_DECIMALS - referenceFeedDecimals_));
        uint256 diff = markPriceWad > referencePriceWad
            ? markPriceWad - referencePriceWad
            : referencePriceWad - markPriceWad;
        if (diff * BPS_DENOMINATOR > maxDeviationBps_ * referencePriceWad) {
            revert HyperCoreReferencePriceDeviation(perpIndex_, markPriceWad, referencePriceWad, maxDeviationBps_);
        }
    }

    /// @dev Reads `latestRoundData()` with a low-level `staticcall`, so a revert, an address without code and short
    ///      return data all surface as `HyperCoreReferenceFeedCallFailed` instead of a decoding error in the caller.
    ///      Decodes five full words and returns the second (`answer`) and the fourth (`updatedAt`).
    function _readReference(address referenceFeed_) private view returns (int256 answer, uint256 updatedAt) {
        // solhint-disable-next-line avoid-low-level-calls
        (bool success, bytes memory data) = referenceFeed_.staticcall(abi.encodeCall(IPriceFeed.latestRoundData, ()));
        if (!success || data.length < LATEST_ROUND_DATA_LENGTH) {
            revert HyperCoreReferenceFeedCallFailed(referenceFeed_);
        }
        (, answer, , updatedAt, ) = abi.decode(data, (uint256, int256, uint256, uint256, uint256));
    }

    /// @dev Reverts `HyperCoreReferencePriceInvalid` for a zero, negative or above-`uint128` answer.
    function _requireValidAnswer(int256 answer_) private pure {
        if (answer_ <= 0 || answer_ > MAX_REFERENCE_ANSWER) {
            revert HyperCoreReferencePriceInvalid(answer_);
        }
    }
}
