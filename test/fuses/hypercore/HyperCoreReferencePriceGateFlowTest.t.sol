// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {Erc4626SupplyFuse, Erc4626SupplyFuseEnterData} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreMarkPriceLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {HyperCoreReferencePriceGateLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperCoreCapitalFlowPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowPreHook.sol";

import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockReferencePriceFeed} from "./mocks/MockReferencePriceFeed.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {HyperCoreGatedHookTestBase} from "./HyperCoreGatedHookTestBase.sol";

/// @title HyperCoreReferencePriceGateFlowTest
/// @notice IL-9777 (K4): the reference price gate through hooks created by `HyperCoreCapitalFlowPreHookFactory`, on the
///         six share-priced flows (deposit, mint, withdraw, redeem, redeemFromRequest, depositWithPermit), for both hook
///         variants (plain and full refresh), on the HyperCore precompile mocks.
/// @dev Every reference state (in band, edges, out of band both ways, stale, `updatedAt` 0, future, zero and negative
///      answer, reverting feed, short return) is applied to both variants and all six flows. A passing state must let the
///      flow through; a stopping state must revert with the exact selector and data of the new gate. In EVERY state
///      Alpha is never blocked: a reduce-only order through `execute` and `updateMarketsBalances` pass (the gate is not
///      wired on those selectors). This holds for a zero mark too: market 55 is valued from the Core account equity, so
///      neither path reads the mark (a market priced from the mark feed, 63, stops refresh at mark zero; fork suites).
///      While a short is open on market 159 the mark is always moved together with the Core oracle, so the existing
///      mark vs Core oracle band (which runs before the new gate) stays quiet and the new gate is the one that reverts;
///      the precedence of the existing band is pinned separately.
contract HyperCoreReferencePriceGateFlowTest is HyperCoreGatedHookTestBase {
    /// @dev Reference-feed (and mark) states a flow can meet.
    enum RefState {
        InBand,
        EdgeUp,
        EdgeDown,
        AgeEqualsMax,
        OutUp,
        OutDown,
        Stale,
        UpdatedAtZero,
        Future,
        ZeroAnswer,
        NegativeAnswer,
        FeedReverts,
        ShortReturn
    }

    uint256 internal constant MARKET_VENUE = IporFusionMarkets.ERC4626_0001;
    uint256 internal constant MARKET_VENUE_EXCLUDED = IporFusionMarkets.ERC4626_0002;
    uint256 internal constant IN_VENUE = 100_000e6;
    uint256 internal constant GAIN = 10_000e6;

    GatedVault internal _gated;
    GatedVault internal _full;

    function setUp() public override {
        super.setUp();
        _gated = _deployGatedVault(HookVariant.Gated);
        _full = _deployGatedVault(HookVariant.FullRefreshGated);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Reference states x both variants x six flows (+ Alpha actions)
    // ---------------------------------------------------------------------------------------------------------

    function testInBandPassesAndAlphaPasses() public {
        _assertState(RefState.InBand);
    }

    /// @dev Exactly the band (200 bps above the reference) passes: equality is allowed.
    function testEdgeUpPasses() public {
        _assertState(RefState.EdgeUp);
    }

    function testEdgeDownPasses() public {
        _assertState(RefState.EdgeDown);
    }

    /// @dev An answer exactly `maxAge` old passes.
    function testAgeEqualsMaxAgePasses() public {
        _assertState(RefState.AgeEqualsMax);
    }

    function testOutOfBandUpReverts() public {
        _assertState(RefState.OutUp);
    }

    function testOutOfBandDownReverts() public {
        _assertState(RefState.OutDown);
    }

    /// @dev `maxAge + 1` seconds old reverts.
    function testStaleReverts() public {
        _assertState(RefState.Stale);
    }

    function testUpdatedAtZeroReverts() public {
        _assertState(RefState.UpdatedAtZero);
    }

    function testFutureUpdatedAtReverts() public {
        _assertState(RefState.Future);
    }

    function testZeroAnswerReverts() public {
        _assertState(RefState.ZeroAnswer);
    }

    function testNegativeAnswerReverts() public {
        _assertState(RefState.NegativeAnswer);
    }

    function testFeedRevertReverts() public {
        _assertState(RefState.FeedReverts);
    }

    /// @dev A call that succeeds but returns 128 bytes (fewer than five words) is a failed feed call.
    function testShortReturnReverts() public {
        _assertState(RefState.ShortReturn);
    }

    /// @dev A gate stop is not sticky: once the reference is fresh again, every flow passes again.
    function testFlowsRecoverWhenReferenceIsFresh() public {
        _openPositions();
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = vaults[i];
            v.feed.setUpdatedAt(block.timestamp - v.maxAge - 1);
            _expectFlowRevert(
                v,
                Flow.Deposit,
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    block.timestamp - v.maxAge - 1,
                    block.timestamp,
                    v.maxAge
                )
            );
            v.feed.setUpdatedAt(block.timestamp);
            assertGt(_runFlow(v, Flow.Deposit), 0, "deposit passes again");
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Zero mark, precedence of the existing band, no Core account
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Zero mark without an open position: the existing band does not look at the market, so the new gate reverts
    ///      `HyperCoreMarkPriceZero(159)` on all six flows, with and without a Core account.
    function testZeroMarkWithoutPositionRevertsMarkErrorOnAllFlows() public {
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector,
            PERP_INDEX
        );
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 pass; pass < 2; ++pass) {
            for (uint256 i; i < 2; ++i) {
                if (pass == 1) {
                    _activateCoreAccount(vaults[i]);
                }
                for (uint256 f; f < 6; ++f) {
                    uint256 snapshot = vm.snapshotState();
                    _setMarkAndOracle(0, ORACLE_RAW);
                    _expectFlowRevert(vaults[i], Flow(f), expected);
                    vm.revertToState(snapshot);
                }
            }
        }
    }

    /// @dev With an open short, a zero mark trips the EXISTING band first (`HyperCoreMarkOracleDeviation`), on all six
    ///      flows and both variants; the new gate is not reached.
    function testZeroMarkWithOpenPositionRevertsOldBandFirst() public {
        _openPositions();
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreValuationLib.HyperCoreMarkOracleDeviation.selector,
            uint32(PERP_INDEX),
            uint64(0),
            ORACLE_RAW
        );
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                _setMarkAndOracle(0, ORACLE_RAW);
                _expectFlowRevert(vaults[i], Flow(f), expected);
                vm.revertToState(snapshot);
            }
        }
    }

    /// @dev Precedence: with an open short, a mark +6% above an unmoved Core oracle (past the default 500 bps band) is
    ///      rejected by the existing band with its full data, although the reference gate would reject it too.
    function testOldBandHasPrecedenceOverReferenceGate() public {
        _openPositions();
        uint64 farMark = uint64((uint256(MARK_RAW) * 106) / 100);
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreValuationLib.HyperCoreMarkOracleDeviation.selector,
            uint32(PERP_INDEX),
            farMark,
            ORACLE_RAW
        );
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                _setMarkAndOracle(farMark, ORACLE_RAW);
                _expectFlowRevert(vaults[i], Flow(f), expected);
                vm.revertToState(snapshot);
            }
        }
    }

    /// @dev Zero mark with an open position: Alpha is not blocked here either. A reduce-only order through `execute` and
    ///      `updateMarketsBalances` both pass, because market 55 is valued from the Core account equity and neither
    ///      path reads the mark (the flows are the ones that stop, see `testZeroMarkWithOpenPositionRevertsOldBandFirst`).
    ///      A zero mark does stop refresh of a market that is priced from the mark feed (market 63, covered by the fork
    ///      suites), not market 55.
    function testZeroMarkWithOpenPositionAlphaPasses() public {
        _openPositions();
        _setMarkAndOracle(0, ORACLE_RAW);
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            _executeReduceOnlyOrder(vaults[i], 1);
            assertGt(coreWriter.lastAction().length, 0, "reduce-only order reached CoreWriter");
            _updateMarketsBalances(vaults[i]);
        }
    }

    /// @dev Zero mark without a position: `updateMarketsBalances` passes too.
    function testZeroMarkWithoutPositionAlphaPasses() public {
        _activateCoreAccount(_gated);
        _activateCoreAccount(_full);
        _setMarkAndOracle(0, ORACLE_RAW);
        _updateMarketsBalances(_gated);
        _updateMarketsBalances(_full);
    }

    /// @dev The gate works without a Core account and without a position: out of band reverts, in band passes.
    function testGateWorksWithoutCoreAccount() public {
        GatedVault[2] memory vaults = [_gated, _full];
        uint64 highMark = _markAtDeviation(300, true);
        for (uint256 i; i < 2; ++i) {
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                assertGt(_runFlow(vaults[i], Flow(f)), 0, "in band passes without an account");
                vm.revertToState(snapshot);

                snapshot = vm.snapshotState();
                _moveMarkWithOracle(highMark);
                _expectFlowRevert(vaults[i], Flow(f), _deviationData(vaults[i], highMark));
                vm.revertToState(snapshot);
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Existing gates 1-3 still work behind the hook
    // ---------------------------------------------------------------------------------------------------------

    /// @dev A pending HyperCore transfer still blocks deposits and redemptions (the existing gates run first).
    function testPendingTransferStillBlocksFlows() public {
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = vaults[i];
            _depositToCore(v, 100e6);

            vm.expectPartialRevert(HyperCorePendingLib.HyperCoreActionPending.selector);
            vm.prank(TestAddresses.USER);
            v.vault.deposit(FLOW_ASSETS, TestAddresses.USER);

            uint256 shares = v.vault.convertToShares(FLOW_ASSETS);
            vm.expectPartialRevert(HyperCorePendingLib.HyperCoreActionPending.selector);
            vm.prank(TestAddresses.USER);
            v.vault.redeem(shares, TestAddresses.USER, TestAddresses.USER);
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Refresh behaviour of the two variants
    // ---------------------------------------------------------------------------------------------------------

    /// @dev FullRefresh refreshes another active market (its cached value follows the venue gain); the plain variant
    ///      refreshes market 55 only and leaves the other market's cache alone.
    function testFullRefreshRefreshesOtherMarketPlainDoesNot() public {
        _addVenue(_gated, MARKET_VENUE, IN_VENUE);
        _addVenue(_full, MARKET_VENUE, IN_VENUE);

        MockERC4626 venueGated = _venueOf[address(_gated.vault)][MARKET_VENUE];
        MockERC4626 venueFull = _venueOf[address(_full.vault)][MARKET_VENUE];
        _gainIn(_gated, venueGated);
        _gainIn(_full, venueFull);

        uint256 cachedGated = _gated.vault.totalAssetsInMarket(MARKET_VENUE);
        uint256 cachedFull = _full.vault.totalAssetsInMarket(MARKET_VENUE);

        assertGt(_runFlow(_gated, Flow.Deposit), 0);
        assertEq(_gated.vault.totalAssetsInMarket(MARKET_VENUE), cachedGated, "plain variant leaves the cache");

        assertGt(_runFlow(_full, Flow.Deposit), 0);
        assertGt(_full.vault.totalAssetsInMarket(MARKET_VENUE), cachedFull, "full refresh updates the other market");
    }

    /// @dev FullRefresh skips the markets listed as pre-hook substrates under the instance address.
    function testFullRefreshSkipsExcludedMarket() public {
        _addVenue(_full, MARKET_VENUE, IN_VENUE);
        _addVenue(_full, MARKET_VENUE_EXCLUDED, IN_VENUE);
        bytes32[] memory excluded = new bytes32[](1);
        excluded[0] = bytes32(MARKET_VENUE_EXCLUDED);
        _wireHooks(_full, _full.hook, excluded);

        _gainIn(_full, _venueOf[address(_full.vault)][MARKET_VENUE]);
        _gainIn(_full, _venueOf[address(_full.vault)][MARKET_VENUE_EXCLUDED]);
        uint256 cachedIncluded = _full.vault.totalAssetsInMarket(MARKET_VENUE);
        uint256 cachedExcluded = _full.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);

        assertGt(_runFlow(_full, Flow.Deposit), 0);

        assertGt(_full.vault.totalAssetsInMarket(MARKET_VENUE), cachedIncluded, "included market refreshed");
        assertEq(
            _full.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED),
            cachedExcluded,
            "excluded market keeps its cache"
        );
    }

    /// @dev With another active market present, a stop state still reverts with the gate's error and Alpha's
    ///      `updateMarketsBalances` (which refreshes both markets) passes.
    function testStopStateWithSecondMarketKeepsAlphaWorking() public {
        _addVenue(_full, MARKET_VENUE, IN_VENUE);
        _openPositions();
        _gainIn(_full, _venueOf[address(_full.vault)][MARKET_VENUE]);
        _full.feed.setUpdatedAt(block.timestamp - _full.maxAge - 1);

        _expectFlowRevert(
            _full,
            Flow.Deposit,
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                block.timestamp - _full.maxAge - 1,
                block.timestamp,
                _full.maxAge
            )
        );
        uint256 cached = _full.vault.totalAssetsInMarket(MARKET_VENUE);
        uint256[] memory ids = new uint256[](2);
        ids[0] = MARKET_ID;
        ids[1] = MARKET_VENUE;
        vm.prank(TestAddresses.ATOMIST);
        _full.vault.updateMarketsBalances(ids);
        assertGt(_full.vault.totalAssetsInMarket(MARKET_VENUE), cached, "Alpha refresh moves the other market");
        _executeReduceOnlyOrder(_full, 7);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Gas (informational)
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Logs the gas of a deposit with the gated hook against the same deposit through the ungated hook. No
    ///      assertion on the numbers (forge versions differ); the gate must only add a positive cost.
    function testLogGasOfDepositWithAndWithoutGate() public {
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = vaults[i];
            uint256 snapshot = vm.snapshotState();
            uint256 gasGated = _depositGas(v);
            vm.revertToState(snapshot);

            _wireHooks(v, address(new HyperCoreCapitalFlowPreHook()), new bytes32[](0));
            uint256 gasPlain = _depositGas(v);
            emit log_named_uint(i == 0 ? "deposit gas, gated hook" : "deposit gas, gated full-refresh hook", gasGated);
            emit log_named_uint("deposit gas, ungated hook (market 55 refresh)", gasPlain);
            assertGt(gasGated, 0);
            assertGt(gasPlain, 0);
            vm.revertToState(snapshot);
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Matrix driver
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Applies `state_` to both variants (a short is open on market 159) and checks all six flows and Alpha.
    function _assertState(RefState state_) private {
        _openPositions();
        GatedVault[2] memory vaults = [_gated, _full];
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = vaults[i];
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                bytes memory revertData = _applyState(v, state_);
                if (revertData.length == 0) {
                    assertGt(_runFlow(v, Flow(f)), 0, "flow passes");
                } else {
                    _expectFlowRevert(v, Flow(f), revertData);
                }
                vm.revertToState(snapshot);
            }

            // Alpha is never blocked by the gate, in any state: reduce-only order and updateMarketsBalances.
            uint256 snapshotAlpha = vm.snapshotState();
            _applyState(v, state_);
            _executeReduceOnlyOrder(v, uint128(1 + uint256(state_)));
            assertGt(coreWriter.lastAction().length, 0, "reduce-only order reached CoreWriter");
            _updateMarketsBalances(v);
            vm.revertToState(snapshotAlpha);
        }
    }

    /// @dev Moves the mark and the feed into `state_`; returns the exact revert data a flow must show (empty = pass).
    function _applyState(GatedVault memory v, RefState state_) private returns (bytes memory revertData) {
        uint256 maxAge = v.maxAge;
        if (state_ == RefState.InBand) {
            return "";
        } else if (state_ == RefState.EdgeUp) {
            _moveMarkWithOracle(_markAtDeviation(v.maxDeviationBps, true));
            return "";
        } else if (state_ == RefState.EdgeDown) {
            _moveMarkWithOracle(_markAtDeviation(v.maxDeviationBps, false));
            return "";
        } else if (state_ == RefState.AgeEqualsMax) {
            v.feed.setUpdatedAt(block.timestamp - maxAge);
            return "";
        } else if (state_ == RefState.OutUp) {
            uint64 mark = _markAtDeviation(v.maxDeviationBps, true) + 1;
            _moveMarkWithOracle(mark);
            return _deviationData(v, mark);
        } else if (state_ == RefState.OutDown) {
            uint64 mark = _markAtDeviation(v.maxDeviationBps, false) - 1;
            _moveMarkWithOracle(mark);
            return _deviationData(v, mark);
        } else if (state_ == RefState.Stale) {
            uint256 updatedAt = block.timestamp - maxAge - 1;
            v.feed.setUpdatedAt(updatedAt);
            return
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    updatedAt,
                    block.timestamp,
                    maxAge
                );
        } else if (state_ == RefState.UpdatedAtZero) {
            v.feed.setUpdatedAt(0);
            return
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    uint256(0),
                    block.timestamp,
                    maxAge
                );
        } else if (state_ == RefState.Future) {
            v.feed.setUpdatedAt(block.timestamp + 1);
            return
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceFromFuture.selector,
                    block.timestamp + 1,
                    block.timestamp
                );
        } else if (state_ == RefState.ZeroAnswer) {
            v.feed.setAnswer(0);
            return
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector,
                    int256(0)
                );
        } else if (state_ == RefState.NegativeAnswer) {
            v.feed.setAnswer(-5);
            return
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector,
                    int256(-5)
                );
        } else if (state_ == RefState.FeedReverts) {
            v.feed.setRevertLatestRoundData(true);
        } else {
            v.feed.setShortReturn(true);
        }
        return
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(v.feed)
            );
    }

    /// @dev Exact data of `HyperCoreReferencePriceDeviation` for `markRaw_` against the unchanged reference answer.
    function _deviationData(GatedVault memory v, uint64 markRaw_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(markRaw_) * 1e14,
                uint256(REFERENCE_ANSWER) * 1e10,
                v.maxDeviationBps
            );
    }

    // ---------------------------------------------------------------------------------------------------------
    // Reference feed decimals (hook created with a non-8-decimal feed, and a feed decimals change after creation)
    // ---------------------------------------------------------------------------------------------------------

    /// @dev A hook created with an 18-decimal feed stores 18 decimals: the answer is used as the reference WAD without
    ///      extra scaling. In band passes, out of band reverts with `refWad == answer`, on all six flows and both variants.
    ///      A hook that hard-coded 8 decimals would scale the answer by 1e10 and fail both assertions.
    function testEighteenDecimalFeedInBandPassesAndOutOfBandReverts() public {
        // 68.7150 USD with 18 decimals, equal to MARK_RAW scaled to 18 decimals.
        _assertFeedDecimals(18, int256(uint256(MARK_RAW) * 1e14), _markAtDeviation(500, true));
    }

    /// @dev Same with a 0-decimal feed (whole USD answer): refWad = answer * 1e18. Mark 68.7150 vs reference 69 is
    ///      about -41 bps (in band); mark 72.0000 is out of band.
    function testZeroDecimalFeedInBandPassesAndOutOfBandReverts() public {
        _assertFeedDecimals(0, int256(69), 720_000);
    }

    /// @dev A non-8, non-18 value (12 decimals) takes the same path.
    function testTwelveDecimalFeedInBandPassesAndOutOfBandReverts() public {
        _assertFeedDecimals(12, int256(uint256(MARK_RAW) * 1e8), _markAtDeviation(500, true));
    }

    /// @dev Fail-closed after a feed decimals change. The hook stored `REFERENCE_FEED_DECIMALS = 8` at creation and
    ///      never re-reads `decimals()`. The feed then switches to 18 decimals and publishes an 18-decimal answer: the
    ///      hook still scales it by 10^(18 - 8), so the reference WAD is 1e10 times too large and the deviation is far
    ///      outside the band. Every flow reverts with the mis-scaled reference in the data (instead of passing silently
    ///      on a wrongly scaled reference), which is the safe direction: stopped flows, Alpha unaffected.
    function testFeedDecimalsChangeAfterCreationFailsClosedOnAllFlows() public {
        _openPositions();
        GatedVault[2] memory vaults = [_gated, _full];
        int256 answer18 = int256(uint256(MARK_RAW) * 1e14);
        // Stored 8 decimals scale the 18-decimal answer by 1e10.
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
            PERP_INDEX,
            uint256(MARK_RAW) * 1e14,
            uint256(answer18) * 1e10,
            DEFAULT_MAX_DEVIATION_BPS
        );
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = vaults[i];
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                v.feed.setDecimals(18);
                v.feed.setAnswer(answer18);
                _expectFlowRevert(v, Flow(f), expected);
                vm.revertToState(snapshot);
            }
            // Alpha is never blocked, even while the flows are stopped.
            uint256 snapshotAlpha = vm.snapshotState();
            v.feed.setDecimals(18);
            v.feed.setAnswer(answer18);
            _executeReduceOnlyOrder(v, 77);
            assertGt(coreWriter.lastAction().length, 0, "reduce-only order reached CoreWriter");
            _updateMarketsBalances(v);
            vm.revertToState(snapshotAlpha);
        }
    }

    /// @dev For both variants: deploys a vault whose hook is created with a `decimals_` feed answering `answer_` (the
    ///      reference equals the base mark), then checks in band (all six flows pass) and out of band (all six flows
    ///      revert with `refWad = answer * 10^(18 - decimals)`), the mark moved to `outMarkRaw_` with the Core oracle.
    function _assertFeedDecimals(uint8 decimals_, int256 answer_, uint64 outMarkRaw_) private {
        for (uint256 i; i < 2; ++i) {
            MockReferencePriceFeed feed = new MockReferencePriceFeed(decimals_, answer_);
            GatedVault memory v = _deployGatedVaultWithFeed(
                i == 0 ? HookVariant.Gated : HookVariant.FullRefreshGated,
                DEFAULT_MAX_DEVIATION_BPS,
                DEFAULT_MAX_AGE,
                feed
            );
            _openPosition(v, DEFAULT_SHORT_SZI);

            bytes memory expected = abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(outMarkRaw_) * 1e14,
                uint256(answer_) * (10 ** (18 - decimals_)),
                DEFAULT_MAX_DEVIATION_BPS
            );
            for (uint256 f; f < 6; ++f) {
                uint256 snapshot = vm.snapshotState();
                assertGt(_runFlow(v, Flow(f)), 0, "in band: flow passes");
                vm.revertToState(snapshot);

                snapshot = vm.snapshotState();
                _moveMarkWithOracle(outMarkRaw_);
                _expectFlowRevert(v, Flow(f), expected);
                vm.revertToState(snapshot);
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    function _openPositions() private {
        _openPosition(_gated, DEFAULT_SHORT_SZI);
        _openPosition(_full, DEFAULT_SHORT_SZI);
    }

    function _depositGas(GatedVault memory v) private returns (uint256 gasUsed) {
        uint256 amount = FLOW_ASSETS;
        PlasmaVault vault = v.vault;
        vm.prank(TestAddresses.USER);
        uint256 before = gasleft();
        vault.deposit(amount, TestAddresses.USER);
        gasUsed = before - gasleft();
    }

    function _depositToCore(GatedVault memory v, uint256 amount_) private {
        // The shared Core state holds one USDC token record; point it at this vault's deposit wallet.
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(v.depositWallet),
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(v.depositFuse),
            abi.encodeWithSelector(
                HyperCoreDepositFuse.enter.selector,
                HyperCoreDepositFuseEnterData({tokenIndex: HyperCoreLib.USDC_TOKEN, amount: amount_})
            )
        );
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(actions);
    }

    mapping(address vault => mapping(uint256 marketId => MockERC4626 venue)) private _venueOf;

    /// @dev Adds an ERC4626 market with its own venue to the vault and supplies `amount_` USDC into it as Alpha.
    function _addVenue(GatedVault memory v, uint256 marketId_, uint256 amount_) private {
        MockERC4626 venue = new MockERC4626(v.usdc, "Venue", "V");
        _venueOf[address(v.vault)][marketId_] = venue;
        Erc4626SupplyFuse supplyFuse = new Erc4626SupplyFuse(marketId_);

        address[] memory fuses = new address[](1);
        fuses[0] = address(supplyFuse);
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(address(venue));

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultGovernance(address(v.vault)).addFuses(fuses);
        PlasmaVaultGovernance(address(v.vault)).addBalanceFuse(marketId_, address(new Erc4626BalanceFuse(marketId_)));
        PlasmaVaultGovernance(address(v.vault)).grantMarketSubstrates(marketId_, substrates);
        vm.stopPrank();

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(supplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(venue), amount_, 0)))
        );
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(actions);
    }

    /// @dev Donates `GAIN` USDC to the venue, so the vault's venue shares are worth more than the cached value.
    function _gainIn(GatedVault memory v, MockERC4626 venue_) private {
        v.usdc.mint(address(venue_), GAIN);
    }
}
