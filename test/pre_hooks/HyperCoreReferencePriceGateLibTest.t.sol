// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HyperCoreReferencePriceGateLib} from "../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperCoreMarkPriceLib} from "../../contracts/fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";
import {HyperCoreLib} from "../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreTestHelper} from "../fuses/hypercore/HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../fuses/hypercore/mocks/MockHyperCorePrecompiles.sol";

/// @dev Exposes the internal functions of `HyperCoreReferencePriceGateLib` for direct testing.
contract HyperCoreReferencePriceGateLibHarness {
    function validateConfig(
        address feed_,
        uint8 szDecimals_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) external view returns (uint8) {
        return HyperCoreReferencePriceGateLib.validateConfig(feed_, szDecimals_, maxDeviationBps_, maxAge_);
    }

    function enforce(
        uint32 perpIndex_,
        uint8 szDecimals_,
        address feed_,
        uint8 feedDecimals_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) external view {
        HyperCoreReferencePriceGateLib.enforce(
            perpIndex_,
            szDecimals_,
            feed_,
            feedDecimals_,
            maxDeviationBps_,
            maxAge_
        );
    }
}

/// @dev Local reference feed with switchable failure modes for `decimals()` and `latestRoundData()`.
contract GateTestReferenceFeed {
    enum Mode {
        Normal,
        Revert,
        Short, // one byte less than the full return data
        Return128 // four words only
    }

    int256 public answer;
    uint256 public updatedAt;
    uint8 public feedDecimals;
    Mode public roundMode;
    Mode public decimalsMode;

    constructor(uint8 feedDecimals_, int256 answer_, uint256 updatedAt_) {
        feedDecimals = feedDecimals_;
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function set(int256 answer_, uint256 updatedAt_) external {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function setRoundMode(Mode mode_) external {
        roundMode = mode_;
    }

    function setDecimalsMode(Mode mode_) external {
        decimalsMode = mode_;
    }

    function decimals() external view returns (uint8) {
        if (decimalsMode == Mode.Revert) {
            revert("decimals");
        }
        if (decimalsMode == Mode.Short) {
            assembly {
                mstore(0, 1)
                return(0, 31)
            }
        }
        return feedDecimals;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        if (roundMode == Mode.Revert) {
            revert("latestRoundData");
        }
        int256 a = answer;
        uint256 u = updatedAt;
        if (roundMode == Mode.Short || roundMode == Mode.Return128) {
            uint256 len = roundMode == Mode.Short ? 159 : 128;
            assembly {
                mstore(0x00, 1)
                mstore(0x20, a)
                mstore(0x40, u)
                mstore(0x60, u)
                mstore(0x80, 1)
                return(0, len)
            }
        }
        return (1, a, u, u, 1);
    }
}

/// @title HyperCoreReferencePriceGateLibTest
/// @notice Tests of `HyperCoreReferencePriceGateLib` through a harness: band and age edges, every error with full
///         data, check order, config validation and a fuzz of the band rule against an independent calculation.
contract HyperCoreReferencePriceGateLibTest is Test {
    address private constant _MARK_PX_PRECOMPILE = 0x0000000000000000000000000000000000000806;
    uint32 private constant _PERP = 159;
    uint8 private constant _SZ = 2;
    uint256 private constant _NOW = 1_000_000;
    uint256 private constant _BPS = 200;
    uint256 private constant _AGE = 3600;
    /// @dev 68.7150 USD with 8 decimals.
    int256 private constant _REF8 = 6_871_500_000;
    uint256 private constant _REF_WAD = 68.715e18;
    /// @dev Raw mark of the plan vector, 68.7150 USD at szDecimals 2.
    uint64 private constant _MARK = 687150;
    /// @dev Raw mark to WAD at szDecimals 2: raw * 10^(12 + 2).
    uint256 private constant _RAW_TO_WAD = 1e14;

    HyperCoreMockState private _core;
    HyperCoreReferencePriceGateLibHarness private _harness;
    GateTestReferenceFeed private _feed;

    function setUp() public {
        vm.warp(_NOW);
        _core = HyperCoreTestHelper.etchPrecompiles(vm);
        _core.setMarkPx(_PERP, _MARK);
        _harness = new HyperCoreReferencePriceGateLibHarness();
        _feed = new GateTestReferenceFeed(8, _REF8, _NOW);
    }

    function _enforce() private view {
        _harness.enforce(_PERP, _SZ, address(_feed), 8, _BPS, _AGE);
    }

    function _deviation(uint256 markRaw_, uint256 refWad_, uint256 bps_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                _PERP,
                markRaw_ * _RAW_TO_WAD,
                refWad_,
                bps_
            );
    }

    // ---------------------------------------------------------------------------------------------
    // Band edges: reference 68.7150 (8 decimals), 200 bps, band 1.3743 -> raw 673407 .. 700893
    // ---------------------------------------------------------------------------------------------

    function testMarkEqualToReferencePasses() public view {
        _enforce();
    }

    function testUpperBandEdgePasses() public {
        _core.setMarkPx(_PERP, 700893);
        _enforce();
    }

    function testUpperBandEdgePlusOneReverts() public {
        _core.setMarkPx(_PERP, 700894);
        vm.expectRevert(_deviation(700894, _REF_WAD, _BPS));
        _enforce();
    }

    function testLowerBandEdgePasses() public {
        _core.setMarkPx(_PERP, 673407);
        _enforce();
    }

    function testLowerBandEdgeMinusOneReverts() public {
        _core.setMarkPx(_PERP, 673406);
        vm.expectRevert(_deviation(673406, _REF_WAD, _BPS));
        _enforce();
    }

    function testBandEdgesWithEighteenDecimalFeed() public {
        GateTestReferenceFeed feed18 = new GateTestReferenceFeed(18, 68.715e18, _NOW);
        _core.setMarkPx(_PERP, 700893);
        _harness.enforce(_PERP, _SZ, address(feed18), 18, _BPS, _AGE);
        _core.setMarkPx(_PERP, 673407);
        _harness.enforce(_PERP, _SZ, address(feed18), 18, _BPS, _AGE);

        _core.setMarkPx(_PERP, 700894);
        vm.expectRevert(_deviation(700894, _REF_WAD, _BPS));
        _harness.enforce(_PERP, _SZ, address(feed18), 18, _BPS, _AGE);

        _core.setMarkPx(_PERP, 673406);
        vm.expectRevert(_deviation(673406, _REF_WAD, _BPS));
        _harness.enforce(_PERP, _SZ, address(feed18), 18, _BPS, _AGE);
    }

    /// @dev Reference 69 USD with 0 decimals, 200 bps, band 1.38 -> raw 676200 .. 703800.
    function testBandEdgesWithZeroDecimalFeed() public {
        GateTestReferenceFeed feed0 = new GateTestReferenceFeed(0, 69, _NOW);
        _core.setMarkPx(_PERP, 703800);
        _harness.enforce(_PERP, _SZ, address(feed0), 0, _BPS, _AGE);
        _core.setMarkPx(_PERP, 676200);
        _harness.enforce(_PERP, _SZ, address(feed0), 0, _BPS, _AGE);

        _core.setMarkPx(_PERP, 703801);
        vm.expectRevert(_deviation(703801, 69e18, _BPS));
        _harness.enforce(_PERP, _SZ, address(feed0), 0, _BPS, _AGE);

        _core.setMarkPx(_PERP, 676199);
        vm.expectRevert(_deviation(676199, 69e18, _BPS));
        _harness.enforce(_PERP, _SZ, address(feed0), 0, _BPS, _AGE);
    }

    function testBandEdgesWithEightDecimalFeedAtMinimumBand() public {
        // 1 bp of 68.7150 is 0.006871500 -> raw 687150 +- 68.715 : 687218 passes (diff 0.0068 < 0.0068715),
        // 687219 deviates by 0.0069 > 0.0068715.
        _core.setMarkPx(_PERP, 687218);
        _harness.enforce(_PERP, _SZ, address(_feed), 8, 1, _AGE);
        _core.setMarkPx(_PERP, 687219);
        vm.expectRevert(_deviation(687219, _REF_WAD, 1));
        _harness.enforce(_PERP, _SZ, address(_feed), 8, 1, _AGE);
    }

    function testHugeReferenceAnswerDoesNotOverflow() public {
        int256 maxAnswer = int256(uint256(type(uint128).max));
        GateTestReferenceFeed feed18 = new GateTestReferenceFeed(18, maxAnswer, _NOW);
        vm.expectRevert(_deviation(_MARK, uint256(maxAnswer), _BPS));
        _harness.enforce(_PERP, _SZ, address(feed18), 18, _BPS, _AGE);

        GateTestReferenceFeed feed0 = new GateTestReferenceFeed(0, maxAnswer, _NOW);
        vm.expectRevert(_deviation(_MARK, uint256(maxAnswer) * 1e18, _BPS));
        _harness.enforce(_PERP, _SZ, address(feed0), 0, _BPS, _AGE);
    }

    // ---------------------------------------------------------------------------------------------
    // Age edges
    // ---------------------------------------------------------------------------------------------

    function testAgeEqualToMaxAgePasses() public {
        _feed.set(_REF8, _NOW - _AGE);
        _enforce();
    }

    function testAgeOneSecondOverMaxAgeReverts() public {
        _feed.set(_REF8, _NOW - _AGE - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                _NOW - _AGE - 1,
                _NOW,
                _AGE
            )
        );
        _enforce();
    }

    function testUpdatedAtEqualToBlockTimestampPasses() public {
        _feed.set(_REF8, _NOW);
        _enforce();
    }

    function testUpdatedAtOneSecondInFutureReverts() public {
        _feed.set(_REF8, _NOW + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceFromFuture.selector,
                _NOW + 1,
                _NOW
            )
        );
        _enforce();
    }

    function testUpdatedAtMaxUintIsFromFuture() public {
        _feed.set(_REF8, type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceFromFuture.selector,
                type(uint256).max,
                _NOW
            )
        );
        _enforce();
    }

    /// @dev `updatedAt == 0` is stale even when `block.timestamp` is below `maxAge` (a feed without timestamps).
    function testUpdatedAtZeroAtSmallTimestampIsStale() public {
        vm.warp(10);
        _feed.set(_REF8, 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector, 0, 10, _AGE)
        );
        _enforce();
    }

    function testUpdatedAtZeroAtTimestampOneIsStale() public {
        vm.warp(1);
        _feed.set(_REF8, 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector, 0, 1, _AGE)
        );
        _enforce();
    }

    function testUpdatedAtZeroAtLargeTimestampIsStale() public {
        _feed.set(_REF8, 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector, 0, _NOW, _AGE)
        );
        _enforce();
    }

    // ---------------------------------------------------------------------------------------------
    // Reference answer and call failures
    // ---------------------------------------------------------------------------------------------

    function testAnswerZeroReverts() public {
        _feed.set(0, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(0))
        );
        _enforce();
    }

    function testAnswerNegativeReverts() public {
        _feed.set(-1, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(-1))
        );
        _enforce();
    }

    function testAnswerAboveUint128MaxReverts() public {
        int256 tooBig = int256(uint256(type(uint128).max)) + 1;
        _feed.set(tooBig, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, tooBig)
        );
        _enforce();
    }

    function testAnswerInt256MinReverts() public {
        _feed.set(type(int256).min, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector,
                type(int256).min
            )
        );
        _enforce();
    }

    function testFeedRevertReverts() public {
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Revert);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _enforce();
    }

    function testFeedReturnDataTooShortReverts() public {
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Short);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _enforce();
    }

    function testFeedReturning128BytesReverts() public {
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Return128);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _enforce();
    }

    function testFeedWithoutCodeReverts() public {
        address noCode = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector, noCode)
        );
        _harness.enforce(_PERP, _SZ, noCode, 8, _BPS, _AGE);
    }

    // ---------------------------------------------------------------------------------------------
    // Mark read failures
    // ---------------------------------------------------------------------------------------------

    function testMarkZeroReverts() public {
        _core.setMarkPx(_PERP, 0);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector, _PERP));
        _enforce();
    }

    function testMarkPrecompileFailureReverts() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, _MARK_PX_PRECOMPILE));
        _enforce();
    }

    // ---------------------------------------------------------------------------------------------
    // Check order of `enforce`
    // ---------------------------------------------------------------------------------------------

    function testOrderStaleAndOutOfBandReportsStale() public {
        _core.setMarkPx(_PERP, 800000);
        _feed.set(_REF8, _NOW - _AGE - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                _NOW - _AGE - 1,
                _NOW,
                _AGE
            )
        );
        _enforce();
    }

    function testOrderFailingFeedAndZeroMarkReportsFeed() public {
        _core.setMarkPx(_PERP, 0);
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Revert);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _enforce();
    }

    function testOrderInvalidAnswerBeforeFutureTimestamp() public {
        _feed.set(0, _NOW + 100);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(0))
        );
        _enforce();
    }

    function testOrderInvalidAnswerBeforeStale() public {
        _feed.set(-5, 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(-5))
        );
        _enforce();
    }

    function testOrderStaleBeforeMarkPrecompileFailure() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        _feed.set(_REF8, _NOW - _AGE - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                _NOW - _AGE - 1,
                _NOW,
                _AGE
            )
        );
        _enforce();
    }

    function testOrderFutureBeforeZeroMark() public {
        _core.setMarkPx(_PERP, 0);
        _feed.set(_REF8, _NOW + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceFromFuture.selector,
                _NOW + 1,
                _NOW
            )
        );
        _enforce();
    }

    function testOrderMarkZeroBeforeBand() public {
        _core.setMarkPx(_PERP, 0);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector, _PERP));
        _enforce();
    }

    function testEnforceInvalidSzDecimalsReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, uint8(9))
        );
        _harness.enforce(_PERP, 9, address(_feed), 8, _BPS, _AGE);
    }

    // ---------------------------------------------------------------------------------------------
    // validateConfig: constants, bounds and result
    // ---------------------------------------------------------------------------------------------

    function testConstants() public pure {
        assertEq(HyperCoreReferencePriceGateLib.MIN_DEVIATION_BPS, 1, "MIN_DEVIATION_BPS");
        assertEq(HyperCoreReferencePriceGateLib.MAX_DEVIATION_BPS_LIMIT, 2000, "MAX_DEVIATION_BPS_LIMIT");
        assertEq(HyperCoreReferencePriceGateLib.MIN_MAX_AGE, 60, "MIN_MAX_AGE");
        assertEq(HyperCoreReferencePriceGateLib.MAX_MAX_AGE, 7 days, "MAX_MAX_AGE");
        assertEq(HyperCoreReferencePriceGateLib.MAX_REFERENCE_FEED_DECIMALS, 18, "MAX_REFERENCE_FEED_DECIMALS");
    }

    function testValidateConfigReturnsFeedDecimals() public {
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "8 decimals");
        GateTestReferenceFeed feed0 = new GateTestReferenceFeed(0, 69, _NOW);
        assertEq(_harness.validateConfig(address(feed0), _SZ, _BPS, _AGE), 0, "0 decimals");
        GateTestReferenceFeed feed18 = new GateTestReferenceFeed(18, 68.715e18, _NOW);
        assertEq(_harness.validateConfig(address(feed18), _SZ, _BPS, _AGE), 18, "18 decimals");
    }

    function testValidateConfigBoundaryValuesPass() public view {
        _harness.validateConfig(address(_feed), 0, 1, 60);
        _harness.validateConfig(address(_feed), 8, 2000, 7 days);
    }

    function testValidateConfigDeviationBelowMinReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                0
            )
        );
        _harness.validateConfig(address(_feed), _SZ, 0, _AGE);
    }

    function testValidateConfigDeviationAboveMaxReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                2001
            )
        );
        _harness.validateConfig(address(_feed), _SZ, 2001, _AGE);
    }

    function testValidateConfigAgeBelowMinReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxAge.selector, 59)
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, 59);
    }

    function testValidateConfigAgeAboveMaxReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxAge.selector,
                7 days + 1
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, 7 days + 1);
    }

    function testValidateConfigSzDecimalsAboveMaxReverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, uint8(9))
        );
        _harness.validateConfig(address(_feed), 9, _BPS, _AGE);
    }

    function testValidateConfigZeroFeedReverts() public {
        vm.expectRevert(HyperCoreReferencePriceGateLib.HyperCoreReferenceGateZeroFeed.selector);
        _harness.validateConfig(address(0), _SZ, _BPS, _AGE);
    }

    function testValidateConfigFeedWithoutCodeReverts() public {
        address noCode = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateFeedWithoutCode.selector,
                noCode
            )
        );
        _harness.validateConfig(noCode, _SZ, _BPS, _AGE);
    }

    function testValidateConfigNineteenDecimalsReverts() public {
        GateTestReferenceFeed feed19 = new GateTestReferenceFeed(19, 1e19, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidFeedDecimals.selector,
                19
            )
        );
        _harness.validateConfig(address(feed19), _SZ, _BPS, _AGE);
    }

    function testValidateConfigDecimalsRevertReverts() public {
        _feed.setDecimalsMode(GateTestReferenceFeed.Mode.Revert);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigDecimalsShortReturnReverts() public {
        _feed.setDecimalsMode(GateTestReferenceFeed.Mode.Short);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigDecimalsOnNonFeedContractReverts() public {
        // The test contract has code but no `decimals()`; the staticcall fails.
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(this)
            )
        );
        _harness.validateConfig(address(this), _SZ, _BPS, _AGE);
    }

    function testValidateConfigAnswerZeroReverts() public {
        _feed.set(0, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(0))
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigAnswerNegativeReverts() public {
        _feed.set(-7, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(-7))
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigAnswerAboveUint128MaxReverts() public {
        int256 tooBig = int256(uint256(type(uint128).max)) + 1;
        _feed.set(tooBig, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, tooBig)
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigAnswerAtUint128MaxPasses() public {
        _feed.set(int256(uint256(type(uint128).max)), _NOW);
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "decimals");
    }

    function testValidateConfigLatestRoundDataFailureReverts() public {
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Revert);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigLatestRoundData128BytesReverts() public {
        _feed.setRoundMode(GateTestReferenceFeed.Mode.Return128);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigOldAnswerPasses() public {
        _feed.set(_REF8, 1);
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "old answer is accepted at creation");
    }

    function testValidateConfigFutureAnswerPasses() public {
        _feed.set(_REF8, _NOW + 1 days);
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "future answer is accepted at creation");
    }

    /// @dev C-004: a feed without a timestamp (for example `HyperCorePerpMarkPriceFeed`) is stale in every `enforce`,
    ///      so it is refused at creation, with the stale error carrying `updatedAt == 0` and `maxAge`.
    function testValidateConfigZeroUpdatedAtReverts() public {
        _feed.set(_REF8, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                uint256(0),
                block.timestamp,
                _AGE
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    /// @dev The smallest non-zero timestamp passes at creation: only the zero case is rejected, the age is not.
    function testValidateConfigUpdatedAtOneSecondPasses() public {
        _feed.set(_REF8, 1);
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "updatedAt 1 is accepted at creation");
    }

    /// @dev An invalid answer is reported before the zero timestamp.
    function testValidateOrderInvalidAnswerBeforeZeroUpdatedAt() public {
        _feed.set(0, 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(0))
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateConfigDoesNotReadPrecompiles() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        assertEq(_harness.validateConfig(address(_feed), _SZ, _BPS, _AGE), 8, "no mark read at creation");
    }

    // ---------------------------------------------------------------------------------------------
    // validateConfig: order when several parameters are wrong
    // ---------------------------------------------------------------------------------------------

    function testValidateOrderZeroFeedFirst() public {
        vm.expectRevert(HyperCoreReferencePriceGateLib.HyperCoreReferenceGateZeroFeed.selector);
        _harness.validateConfig(address(0), 9, 0, 0);
    }

    function testValidateOrderNoCodeBeforeSzDecimals() public {
        address noCode = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateFeedWithoutCode.selector,
                noCode
            )
        );
        _harness.validateConfig(noCode, 9, 0, 0);
    }

    function testValidateOrderSzDecimalsBeforeDeviation() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, uint8(9))
        );
        _harness.validateConfig(address(_feed), 9, 0, 0);
    }

    function testValidateOrderDeviationBeforeAge() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                0
            )
        );
        _harness.validateConfig(address(_feed), _SZ, 0, 0);
    }

    function testValidateOrderAgeBeforeFeedReads() public {
        _feed.setDecimalsMode(GateTestReferenceFeed.Mode.Revert);
        _feed.set(0, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxAge.selector, 0)
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, 0);
    }

    function testValidateOrderDecimalsReadBeforeAnswer() public {
        _feed.setDecimalsMode(GateTestReferenceFeed.Mode.Revert);
        _feed.set(0, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(_feed)
            )
        );
        _harness.validateConfig(address(_feed), _SZ, _BPS, _AGE);
    }

    function testValidateOrderTooManyDecimalsBeforeAnswer() public {
        GateTestReferenceFeed feed19 = new GateTestReferenceFeed(19, 0, _NOW);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidFeedDecimals.selector,
                19
            )
        );
        _harness.validateConfig(address(feed19), _SZ, _BPS, _AGE);
    }

    // ---------------------------------------------------------------------------------------------
    // Fuzz of the band rule against an independent calculation
    // ---------------------------------------------------------------------------------------------

    /// @dev Independent band rule: with an integer deviation, `diff * 10000 > bps * ref` holds exactly when
    ///      `diff > floor(ref * bps / 10000)`. Uses division instead of the library's cross multiplication.
    function _expectDeviation(uint256 markWad_, uint256 refWad_, uint256 bps_) private pure returns (bool) {
        uint256 diff = markWad_ > refWad_ ? markWad_ - refWad_ : refWad_ - markWad_;
        return diff > (refWad_ * bps_) / 10_000;
    }

    function _runFuzzCase(
        uint64 rawMark_,
        uint8 szDecimals_,
        uint128 answer_,
        uint8 feedDecimals_,
        uint256 bps_
    ) private {
        _core.setMarkPx(_PERP, rawMark_);
        GateTestReferenceFeed feed = new GateTestReferenceFeed(feedDecimals_, int256(uint256(answer_)), _NOW);
        uint256 markWad = uint256(rawMark_) * 10 ** (12 + szDecimals_);
        uint256 refWad = uint256(answer_) * 10 ** (18 - feedDecimals_);
        if (_expectDeviation(markWad, refWad, bps_)) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                    _PERP,
                    markWad,
                    refWad,
                    bps_
                )
            );
        }
        _harness.enforce(_PERP, szDecimals_, address(feed), feedDecimals_, bps_, _AGE);
    }

    /// @dev Unconstrained inputs: almost always outside the band, covers the full numeric range.
    function testFuzzBandRuleRandomInputs(
        uint64 rawMark_,
        uint8 szDecimals_,
        uint128 answer_,
        uint8 feedDecimals_,
        uint16 bps_
    ) public {
        rawMark_ = uint64(bound(rawMark_, 1, type(uint64).max));
        szDecimals_ = uint8(bound(szDecimals_, 0, 8));
        answer_ = uint128(bound(answer_, 1, type(uint128).max));
        feedDecimals_ = uint8(bound(feedDecimals_, 0, 18));
        uint256 bps = bound(bps_, 1, 2000);
        _runFuzzCase(rawMark_, szDecimals_, answer_, feedDecimals_, bps);
    }

    /// @dev Reference built around the mark, so inputs land on both sides of the band edge.
    function testFuzzBandRuleNearEdge(
        uint64 rawMark_,
        uint8 szDecimals_,
        uint8 feedDecimalsSelector_,
        uint16 bps_,
        int16 offset_
    ) public {
        rawMark_ = uint64(bound(rawMark_, 1_000, 1e15));
        szDecimals_ = uint8(bound(szDecimals_, 0, 8));
        uint8 feedDecimals = feedDecimalsSelector_ % 2 == 0 ? 8 : 18;
        uint256 bps = bound(bps_, 1, 2000);

        uint256 markWad = uint256(rawMark_) * 10 ** (12 + szDecimals_);
        // Reference = mark scaled by (10000 +- offset) / 10000 around the band edge, offset within +-2 bps of it.
        int256 deltaBps = int256(bps) + int256(bound(int256(offset_), -2, 2));
        bool above = feedDecimalsSelector_ % 4 < 2;
        // Mark above reference by `deltaBps`: ref = mark * 10000 / (10000 + deltaBps); below: ref = mark * 10000 / (10000 - deltaBps).
        uint256 refWadExact = above
            ? (markWad * 10_000) / uint256(10_000 + deltaBps)
            : (markWad * 10_000) / uint256(10_000 - deltaBps);
        uint256 answer = refWadExact / 10 ** (18 - feedDecimals);
        if (answer == 0 || answer > type(uint128).max) {
            return;
        }
        _runFuzzCase(rawMark_, szDecimals_, uint128(answer), feedDecimals, bps);
    }

    /// @dev Age rule: reverts exactly when `block.timestamp - updatedAt > maxAge`.
    function testFuzzAgeRule(uint256 age_, uint256 maxAge_) public {
        maxAge_ = bound(maxAge_, 60, 7 days);
        age_ = bound(age_, 0, _NOW - 1);
        _feed.set(_REF8, _NOW - age_);
        if (_NOW - age_ == 0) {
            return;
        }
        if (age_ > maxAge_) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    _NOW - age_,
                    _NOW,
                    maxAge_
                )
            );
        }
        _harness.enforce(_PERP, _SZ, address(_feed), 8, _BPS, maxAge_);
    }
}
