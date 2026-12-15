// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IPreHook} from "../IPreHook.sol";
import {PlasmaVault} from "../../../vaults/PlasmaVault.sol";
import {IporFusionMarkets} from "../../../libraries/IporFusionMarkets.sol";
import {HyperCoreHookWiringLib} from "../../../fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCoreCapitalFlowGatesLib} from "./HyperCoreCapitalFlowGatesLib.sol";
import {HyperCoreReferencePriceGateLib} from "./HyperCoreReferencePriceGateLib.sol";

/// @title HyperCoreCapitalFlowGatedPreHook
/// @notice Gated variant of `HyperCoreCapitalFlowPreHook` (IL-9777): the same gates, then a reference price gate for
///         one HyperCore perp market, then a refresh of market 55 only. Share-priced capital flows revert while the live
///         HyperCore mark price of the market deviates from an external reference price feed beyond a band, or while the
///         reference answer is invalid, too old or from the future.
/// @dev Parameters are fixed per instance. The perp market (`PERP_INDEX`, `SZ_DECIMALS`), the reference feed
///      (`REFERENCE_FEED`, `REFERENCE_FEED_DECIMALS`), the band (`MAX_DEVIATION_BPS`) and the maximum answer age
///      (`MAX_AGE`) are public immutables set in the constructor; they live in the hook code, so they apply in the
///      vault context when `PreHooksHandler` delegatecalls the hook. An instance cannot be changed: a different feed or
///      band means a new instance, wired in place of the old one. The constructor validates the parameters with
///      `HyperCoreReferencePriceGateLib.validateConfig` (bounds, reference feed with code, positive answer), so an
///      instance deployed directly has the same guarantees as one created by `HyperCoreCapitalFlowPreHookFactory`. No
///      HyperCore precompile is read in the constructor.
///
///      INVARIANT (a Hooks V2 port, IL-9490, must keep it): before a share-priced flow is priced, the gates of
///      `HyperCoreCapitalFlowGatesLib.enforcePricingGates()` pass first and unchanged, then the reference price gate
///      passes, then market 55 is refreshed. The existing mark-vs-Core-oracle band keeps precedence: with an open
///      position on the market, a mark that deviates from the Core oracle beyond `MaxMarkOracleDeviationBps`, or a zero
///      mark, reverts `HyperCoreMarkOracleDeviation` before the reference gate is reached. The reference gate adds
///      protection against a mark and Core oracle that move together, and it also runs without a Core account or an
///      open position.
///
///      Flows only: the gate runs on the six share-priced flows (deposit, depositWithPermit, mint, withdraw, redeem,
///      redeemFromRequest). `execute` and `updateMarketsBalances` are never gated: under those selectors the hook
///      reverts `HyperCorePreHookWrongSelector`, so the manager can de-risk (for example with reduce-only orders) while
///      the gate holds the flows. Use `HyperCorePendingActionPreHook` on those two selectors.
///
///      Creation and wiring. The instance is created by `HyperCoreCapitalFlowPreHookFactory` or deployed directly. The
///      installer (the account with `PRE_HOOKS_MANAGER_ROLE`) decides where to wire it. The protection is worth exactly
///      as much as the reference feed of this instance: the constructor and the factory registry do not prove that the
///      feed is reliable or independent of HyperCore, and a wrong or malicious feed can stop the flows or switch the
///      protection off, so whoever wires the hook checks `REFERENCE_FEED()` and the other constants first.
///
///      Wiring in the wrong place has four consequences:
///      1. On a vault without market 55 (HyperCore) the refresh calls `updateMarketsBalances` for a market without a
///         balance fuse and the flows revert.
///      2. On fewer than the six flow selectors the missing flows are not gated (and the HyperCore action fuses refuse
///         to create Core exposure, `HyperCoreHookWiringLib.requireCapitalFlowWired`, IL-8529).
///      3. On `execute` or `updateMarketsBalances` the hook reverts `HyperCorePreHookWrongSelector` (recursion or
///         settlement deadlock otherwise).
///      4. On other `restricted` vault functions the hook runs the flow gates and a market refresh that those functions
///         do not expect; do not wire it there.
///
///      The hook exposes the same marker `HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID()` as `HyperCoreCapitalFlowPreHook`, so the
///      HyperCore action fuses and governance accept it as the capital-flow hook. This hook refreshes market 55 only; on
///      a vault that mixes HyperCore with other markets use `HyperCoreCapitalFlowFullRefreshGatedPreHook`. The vault
///      must grant itself UPDATE_MARKETS_BALANCES_ROLE; the ContextManager notes of `HyperCoreCapitalFlowPreHook` apply
///      unchanged.
contract HyperCoreCapitalFlowGatedPreHook is IPreHook {
    /// @notice Read index of the perp market whose mark price is checked (not the CoreWriter action asset for HIP-3).
    uint32 public immutable PERP_INDEX;
    /// @notice `szDecimals` of the perp market.
    uint8 public immutable SZ_DECIMALS;
    /// @notice Reference price feed the mark price is compared with.
    address public immutable REFERENCE_FEED;
    /// @notice `decimals()` of the reference feed, read once at creation.
    uint8 public immutable REFERENCE_FEED_DECIMALS;
    /// @notice Band around the reference price, in basis points of the reference price.
    uint256 public immutable MAX_DEVIATION_BPS;
    /// @notice Maximum age of the reference answer, in seconds.
    uint256 public immutable MAX_AGE;

    /// @notice The hook was run under a selector it must not be wired on.
    error HyperCorePreHookWrongSelector(bytes4 selector);

    /// @param perpIndex_ Read index of the perp market.
    /// @param szDecimals_ `szDecimals` of the perp market, at most 8.
    /// @param referenceFeed_ Reference price feed (`IPriceFeed` / Chainlink aggregator shape).
    /// @param maxDeviationBps_ Band in basis points, in [1, 2000].
    /// @param maxAge_ Maximum answer age in seconds, in [60, 7 days].
    constructor(
        uint32 perpIndex_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) {
        REFERENCE_FEED_DECIMALS = HyperCoreReferencePriceGateLib.validateConfig(
            referenceFeed_,
            szDecimals_,
            maxDeviationBps_,
            maxAge_
        );
        PERP_INDEX = perpIndex_;
        SZ_DECIMALS = szDecimals_;
        REFERENCE_FEED = referenceFeed_;
        MAX_DEVIATION_BPS = maxDeviationBps_;
        MAX_AGE = maxAge_;
    }

    /// @notice Marker identifying a HyperCore capital-flow hook; read by `HyperCoreHookWiringLib`.
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external pure returns (bytes32) {
        return HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID;
    }

    /// @notice Pre-hook entry point called by the vault for the selector being executed.
    /// @dev Runs the body of the ungated hook plus the reference price gate. It is meant for the six share-priced
    ///      flows (deposit, depositWithPermit, mint, withdraw, redeem, redeemFromRequest) and runs for every selector
    ///      except `execute` and `updateMarketsBalances`. After the wrong-selector check it runs
    ///      `HyperCoreCapitalFlowGatesLib.enforcePricingGates()`, then `HyperCoreReferencePriceGateLib.enforce`
    ///      (reference feed, mark price, deviation band), then refreshes the market balances of the HyperCore market only.
    ///      Reverts `HyperCorePreHookWrongSelector` for `execute` and `updateMarketsBalances`, so the manager can
    ///      still de-risk while the gate holds flows. A failed gate reverts with the gate's own error
    ///      (`HyperCoreReferenceFeedCallFailed`, `HyperCoreReferencePriceInvalid`, `HyperCoreReferencePriceFromFuture`,
    ///      `HyperCoreReferencePriceStale`, `HyperCoreReferencePriceDeviation`) or the pricing gates' errors.
    /// @param selector_ Selector of the vault function that triggered the pre-hook.
    function run(bytes4 selector_) external {
        if (selector_ == PlasmaVault.execute.selector || selector_ == PlasmaVault.updateMarketsBalances.selector) {
            revert HyperCorePreHookWrongSelector(selector_);
        }
        HyperCoreCapitalFlowGatesLib.enforcePricingGates();
        HyperCoreReferencePriceGateLib.enforce(
            PERP_INDEX,
            SZ_DECIMALS,
            REFERENCE_FEED,
            REFERENCE_FEED_DECIMALS,
            MAX_DEVIATION_BPS,
            MAX_AGE
        );

        uint256[] memory markets_ = new uint256[](1);
        markets_[0] = IporFusionMarkets.HYPERCORE;
        PlasmaVault(address(this)).updateMarketsBalances(markets_);
    }
}
