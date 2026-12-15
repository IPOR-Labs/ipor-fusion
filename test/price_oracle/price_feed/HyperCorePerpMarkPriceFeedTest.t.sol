// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test} from "forge-std/Test.sol";
import {HyperCorePerpMarkPriceFeed} from "../../../contracts/price_oracle/price_feed/HyperCorePerpMarkPriceFeed.sol";
import {IPriceFeed} from "../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {HyperCoreMarkPriceLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {PriceOracleMiddlewareManager} from "../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {HyperCoreTestHelper} from "../../fuses/hypercore/HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../../fuses/hypercore/mocks/MockHyperCorePrecompiles.sol";

/// @dev Exposes the internal `HyperCoreMarkPriceLib` functions for direct testing.
contract HyperCoreMarkPriceLibHarness {
    function markPriceWad(uint32 perpIndex_, uint8 szDecimals_) external view returns (uint256) {
        return HyperCoreMarkPriceLib.markPriceWad(perpIndex_, szDecimals_);
    }

    function validateSzDecimals(uint8 szDecimals_) external pure {
        HyperCoreMarkPriceLib.validateSzDecimals(szDecimals_);
    }
}

/// @dev Minimal fallback middleware of the price manager; it reports the USD quote currency and prices every asset
///      it is asked for (the quote asset USDC) at exactly 1 USD with 18 decimals.
contract MarkPriceFeedTestMiddleware {
    address public constant QUOTE_CURRENCY = address(0x0000000000000000000000000000000000000348);

    function getAssetPrice(address) external pure returns (uint256, uint256) {
        return (1e18, 18);
    }
}

/// @dev Fixed-answer price feed with 18 decimals (a manager-level USDC override).
contract MarkPriceFeedFixedFeed {
    int256 public immutable ANSWER;

    constructor(int256 answer_) {
        ANSWER = answer_;
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (0, ANSWER, 0, 0, 0);
    }
}

/// @dev Base middleware that prices USDC at 1.00 itself and, when a mark feed is registered for WHYPE in it, prices
///      WHYPE through that feed (so the feed's `msg.sender` is this base middleware, as in the real
///      `PriceOracleMiddleware`).
contract MarkPriceFeedTestBaseMiddleware {
    address public constant QUOTE_CURRENCY = address(0x0000000000000000000000000000000000000348);
    address public whype;
    address public whypeFeed;

    function setWhypeFeed(address whype_, address feed_) external {
        whype = whype_;
        whypeFeed = feed_;
    }

    function getAssetPrice(address asset_) external view returns (uint256, uint256) {
        if (whypeFeed != address(0) && asset_ == whype) {
            (, int256 answer, , , ) = IPriceFeed(whypeFeed).latestRoundData();
            return (uint256(answer), 18);
        }
        return (1e18, 18);
    }
}

/// @dev Mock price middleware: settable quote-asset price; forwards `latestRoundData` so the feed sees it as msg.sender.
contract MarkPriceFeedMockMiddleware {
    uint256 public price = 1e8;
    uint256 public priceDecimals = 8;

    function setPrice(uint256 price_, uint256 decimals_) external {
        price = price_;
        priceDecimals = decimals_;
    }

    function getAssetPrice(address) external view returns (uint256, uint256) {
        return (price, priceDecimals);
    }

    function read(address feed_) external view returns (int256 answer_) {
        (, answer_, , , ) = IPriceFeed(feed_).latestRoundData();
    }
}

/// @title HyperCorePerpMarkPriceFeedTest
/// @notice Tests of `HyperCorePerpMarkPriceFeed`, `HyperCoreMarkPriceLib` and the vault price manager path.
contract HyperCorePerpMarkPriceFeedTest is Test {
    address private constant _MARK_PX_PRECOMPILE = 0x0000000000000000000000000000000000000806;
    address private constant _AUTHORITY = address(0xA11CE);
    address private constant _USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address private constant _WHYPE = address(0x5555555555555555555555555555555555555555);

    /// @dev HYPE read index and szDecimals on HyperCore.
    uint32 private constant _PERP_INDEX = 159;
    uint8 private constant _SZ_DECIMALS = 2;
    /// @dev Raw HYPE mark of the plan vector: 687150 / 10^(6 - 2) = 68.7150 USD.
    uint64 private constant _RAW_MARK = 687150;

    HyperCoreMockState private _core;
    HyperCorePerpMarkPriceFeed private _feed;
    HyperCoreMarkPriceLibHarness private _harness;
    MarkPriceFeedMockMiddleware private _mw;

    function setUp() public {
        _core = HyperCoreTestHelper.etchPrecompiles(vm);
        _core.setMarkPx(_PERP_INDEX, _RAW_MARK);
        _feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, _USDC);
        _mw = new MarkPriceFeedMockMiddleware();
        _harness = new HyperCoreMarkPriceLibHarness();
    }

    // ---------------------------------------------------------------------------------------------
    // Feed
    // ---------------------------------------------------------------------------------------------

    function testDecimalsIs18() public view {
        assertEq(_feed.decimals(), 18, "decimals");
    }

    function testImmutablesAreStored() public view {
        assertEq(_feed.PERP_INDEX(), _PERP_INDEX, "PERP_INDEX");
        assertEq(_feed.SZ_DECIMALS(), _SZ_DECIMALS, "SZ_DECIMALS");
    }

    function testLatestRoundDataVector() public {
        vm.prank(address(_mw));
        (uint80 roundId, int256 price, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) = _feed
            .latestRoundData();
        assertEq(price, 68.715e18, "price 687150 at szDecimals 2 is 68.7150e18");
        assertEq(roundId, 0, "roundId");
        assertEq(startedAt, 0, "startedAt");
        assertEq(updatedAt, 0, "updatedAt");
        assertEq(answeredInRound, 0, "answeredInRound");
    }

    function testLatestRoundDataFollowsLiveMark() public {
        _core.setMarkPx(_PERP_INDEX, 700000);
        int256 price = _mw.read(address(_feed));
        assertEq(price, 70e18, "price follows the live mark");
    }

    /// @dev Every szDecimals 0..8 with the same raw price: result = raw * 10^(12 + szDecimals).
    function testScaleForEverySzDecimals() public {
        for (uint8 sz; sz <= 8; ++sz) {
            HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, sz, _USDC);
            int256 price = _mw.read(address(feed));
            assertEq(uint256(price), uint256(_RAW_MARK) * 10 ** (12 + sz), "scale");
            assertEq(_harness_markPrice(sz), uint256(price), "library and feed agree");
        }
    }

    function testLargestRawPriceAtLargestSzDecimals() public {
        _core.setMarkPx(_PERP_INDEX, type(uint64).max);
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, 8, _USDC);
        int256 price = _mw.read(address(feed));
        assertEq(uint256(price), uint256(type(uint64).max) * 1e20, "max raw price at szDecimals 8");
        assertGt(price, 0, "fits in int256 and is positive");
    }

    function testFuzzScale(uint8 szDecimals_, uint64 rawPrice_) public {
        szDecimals_ = uint8(bound(szDecimals_, 0, 8));
        rawPrice_ = uint64(bound(rawPrice_, 1, type(uint64).max));
        _core.setMarkPx(_PERP_INDEX, rawPrice_);
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, szDecimals_, _USDC);

        int256 price = _mw.read(address(feed));

        assertEq(uint256(price), uint256(rawPrice_) * 10 ** (12 + szDecimals_), "fuzz scale");
    }

    function testFeedReadsConfiguredIndexOnly() public {
        _core.setMarkPx(160, 1234);
        HyperCorePerpMarkPriceFeed other = new HyperCorePerpMarkPriceFeed(160, 2, _USDC);
        int256 otherPrice = _mw.read(address(other));
        int256 price = _mw.read(address(_feed));
        assertEq(uint256(otherPrice), 1234 * 1e14, "other market");
        assertEq(uint256(price), uint256(_RAW_MARK) * 1e14, "configured market unaffected");
    }

    function testLatestRoundDataRevertsOnZeroMark() public {
        _core.setMarkPx(_PERP_INDEX, 0);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector, _PERP_INDEX));
        _mw.read(address(_feed));
    }

    function testLatestRoundDataRevertsOnForcedPrecompileFailure() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, _MARK_PX_PRECOMPILE));
        _mw.read(address(_feed));
    }

    function testLatestRoundDataRevertsWhenNoCodeAtPrecompile() public {
        vm.etch(_MARK_PX_PRECOMPILE, hex"");
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, _MARK_PX_PRECOMPILE));
        _mw.read(address(_feed));
    }

    function testConstructorRevertsForSzDecimalsAboveMax() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, 9));
        new HyperCorePerpMarkPriceFeed(_PERP_INDEX, 9, _USDC);
    }

    function testConstructorAcceptsSzDecimalsBoundary() public {
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, 8, _USDC);
        assertEq(feed.SZ_DECIMALS(), 8, "szDecimals 8 accepted");
    }

    function testDeploySucceedsWithoutCodeAtPrecompile() public {
        vm.etch(_MARK_PX_PRECOMPILE, hex"");
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, _USDC);
        assertEq(feed.PERP_INDEX(), _PERP_INDEX, "deployed without a precompile read");
        assertEq(feed.decimals(), 18, "decimals needs no precompile");
    }

    function testDeploySucceedsWhilePrecompileFails() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, _USDC);
        assertEq(feed.SZ_DECIMALS(), _SZ_DECIMALS, "deployed while the read fails");
    }

    function testDeploySucceedsWhileMarkIsZero() public {
        _core.setMarkPx(_PERP_INDEX, 0);
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, _USDC);
        assertEq(feed.PERP_INDEX(), _PERP_INDEX, "deployed while the mark is zero");
    }

    // ---------------------------------------------------------------------------------------------
    // Quote asset (C-001)
    // ---------------------------------------------------------------------------------------------

    function testQuoteAssetIsStored() public view {
        assertEq(_feed.QUOTE_ASSET(), _USDC, "QUOTE_ASSET");
    }

    function testParUsdcEqualsMarkWad() public {
        _mw.setPrice(1e8, 8);
        assertEq(_mw.read(address(_feed)), 68.715e18, "par USDC leaves the mark unchanged");
    }

    function testDepeggedUsdcScalesMark() public {
        _mw.setPrice(0.9e8, 8);
        assertEq(_mw.read(address(_feed)), 61.8435e18, "0.90 USDC gives 0.9 x mark");
    }

    function testQuoteDecimals6() public {
        _mw.setPrice(0.9e6, 6);
        assertEq(_mw.read(address(_feed)), 61.8435e18, "6 decimals");
    }

    function testQuoteDecimals8() public {
        _mw.setPrice(0.9e8, 8);
        assertEq(_mw.read(address(_feed)), 61.8435e18, "8 decimals");
    }

    function testQuoteDecimals18() public {
        _mw.setPrice(0.9e18, 18);
        assertEq(_mw.read(address(_feed)), 61.8435e18, "18 decimals");
    }

    function testZeroQuotePriceReverts() public {
        _mw.setPrice(0, 8);
        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        _mw.read(address(_feed));
    }

    function testProductRoundingToZeroReverts() public {
        // mark 1e12 * 10^2 raw units is far above 1, so force a tiny quote price: 1 unit at 18 decimals
        _core.setMarkPx(_PERP_INDEX, 1);
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, 0, _USDC);
        // markWad = 1e12; quote 1 with 18 decimals -> 1e12 * 1 / 1e18 = 0
        _mw.setPrice(1, 18);
        vm.expectRevert(HyperCorePerpMarkPriceFeed.HyperCorePerpMarkPriceFeedZeroPrice.selector);
        _mw.read(address(feed));
    }

    function testZeroMarkStillRevertsWithMarkError() public {
        _core.setMarkPx(_PERP_INDEX, 0);
        _mw.setPrice(1e8, 8);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector, _PERP_INDEX));
        _mw.read(address(_feed));
    }

    function testConstructorRevertsOnZeroQuoteAsset() public {
        vm.expectRevert(HyperCorePerpMarkPriceFeed.HyperCorePerpMarkPriceFeedZeroQuoteAsset.selector);
        new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, address(0));
    }

    /// @dev The constructor must not call the quote asset or any middleware: a quote asset with no code deploys.
    function testConstructorMakesNoExternalCall() public {
        address quote = address(0xdead0001);
        vm.expectCall(quote, "", 0); // zero calls expected
        HyperCorePerpMarkPriceFeed feed = new HyperCorePerpMarkPriceFeed(_PERP_INDEX, _SZ_DECIMALS, quote);
        assertEq(feed.QUOTE_ASSET(), quote, "stored without any call");
    }

    /// @dev A direct call by a sender that is not a middleware (no `getAssetPrice`) reverts.
    function testDirectCallReverts() public {
        vm.expectRevert();
        _feed.latestRoundData();
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        _feed.latestRoundData();
    }

    function testFuzzMarkTimesQuote(uint64 rawPrice_, uint128 quotePrice_, uint8 quoteDecimals_) public {
        rawPrice_ = uint64(bound(rawPrice_, 1, type(uint64).max));
        quoteDecimals_ = uint8(bound(quoteDecimals_, 0, 18));
        quotePrice_ = uint128(bound(quotePrice_, 1, type(uint128).max));
        _core.setMarkPx(_PERP_INDEX, rawPrice_);
        _mw.setPrice(quotePrice_, quoteDecimals_);
        uint256 markWad = uint256(rawPrice_) * 1e14;
        uint256 expected = Math.mulDiv(markWad, quotePrice_, 10 ** quoteDecimals_);
        if (expected == 0) {
            vm.expectRevert(HyperCorePerpMarkPriceFeed.HyperCorePerpMarkPriceFeedZeroPrice.selector);
            _mw.read(address(_feed));
        } else {
            assertEq(uint256(_mw.read(address(_feed))), expected, "fuzz mulDiv");
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Library
    // ---------------------------------------------------------------------------------------------

    function testLibraryConstants() public pure {
        assertEq(HyperCoreMarkPriceLib.MAX_SZ_DECIMALS, 8, "MAX_SZ_DECIMALS");
        assertEq(HyperCoreMarkPriceLib.MARK_PRICE_DECIMALS, 18, "MARK_PRICE_DECIMALS");
    }

    function testLibraryMarkPriceWadVector() public view {
        assertEq(_harness.markPriceWad(_PERP_INDEX, _SZ_DECIMALS), 68.715e18, "vector");
    }

    function testLibraryValidateSzDecimals() public {
        _harness.validateSzDecimals(0);
        _harness.validateSzDecimals(8);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, 9));
        _harness.validateSzDecimals(9);
    }

    function testLibraryFuzzInvalidSzDecimalsRevert(uint8 szDecimals_) public {
        szDecimals_ = uint8(bound(szDecimals_, 9, type(uint8).max));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, szDecimals_)
        );
        _harness.markPriceWad(_PERP_INDEX, szDecimals_);
    }

    /// @dev `szDecimals` is validated before the precompile is read, so the validation error wins over a failed read.
    function testLibraryValidatesSzDecimalsBeforeRead() public {
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, 9));
        _harness.markPriceWad(_PERP_INDEX, 9);
    }

    /// @dev A failed read wins over the zero check: the failure reverts before a price is decoded.
    function testLibraryReadFailureBeforeZeroCheck() public {
        _core.setMarkPx(_PERP_INDEX, 0);
        _core.setFail(_MARK_PX_PRECOMPILE, true);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, _MARK_PX_PRECOMPILE));
        _harness.markPriceWad(_PERP_INDEX, _SZ_DECIMALS);
    }

    function testLibraryZeroMarkRevertsWithPerpIndex() public {
        _core.setMarkPx(_PERP_INDEX, 0);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceZero.selector, _PERP_INDEX));
        _harness.markPriceWad(_PERP_INDEX, _SZ_DECIMALS);
    }

    // ---------------------------------------------------------------------------------------------
    // Vault price manager path
    // ---------------------------------------------------------------------------------------------

    function testManagerReturnsMarkPriceForWhype() public {
        PriceOracleMiddlewareManager manager = _managerWithWhypeFeed();

        (uint256 price, uint256 decimals) = manager.getAssetPrice(_WHYPE);

        assertEq(price, 68.715e18, "WHYPE price from the mark feed");
        assertEq(decimals, 18, "decimals");
    }

    function testManagerFollowsLiveMark() public {
        PriceOracleMiddlewareManager manager = _managerWithWhypeFeed();
        _core.setMarkPx(_PERP_INDEX, 687145);

        (uint256 price, uint256 decimals) = manager.getAssetPrice(_WHYPE);

        assertEq(price, 68.7145e18, "WHYPE price follows the mark");
        assertEq(decimals, 18, "decimals");
    }

    function testManagerRevertsUnexpectedPriceResultOnZeroMark() public {
        PriceOracleMiddlewareManager manager = _managerWithWhypeFeed();
        _core.setMarkPx(_PERP_INDEX, 0);

        vm.expectRevert(PriceOracleMiddlewareManager.UnexpectedPriceResult.selector);
        manager.getAssetPrice(_WHYPE);
    }

    function testManagerRevertsUnexpectedPriceResultOnPrecompileFailure() public {
        PriceOracleMiddlewareManager manager = _managerWithWhypeFeed();
        _core.setFail(_MARK_PX_PRECOMPILE, true);

        vm.expectRevert(PriceOracleMiddlewareManager.UnexpectedPriceResult.selector);
        manager.getAssetPrice(_WHYPE);
    }

    function testManagerRevertsUnexpectedPriceResultWhenNoCodeAtPrecompile() public {
        PriceOracleMiddlewareManager manager = _managerWithWhypeFeed();
        vm.etch(_MARK_PX_PRECOMPILE, hex"");

        vm.expectRevert(PriceOracleMiddlewareManager.UnexpectedPriceResult.selector);
        manager.getAssetPrice(_WHYPE);
    }

    // ---------------------------------------------------------------------------------------------
    // Quote price source (characterization)
    // ---------------------------------------------------------------------------------------------

    /// @dev Feed registered as the WHYPE source in the vault's manager: the feed's msg.sender is the manager, so the
    ///      quote price is the manager's USDC override (0.99), the same price the perp-equity leg uses.
    function testRegisteredInManagerUsesManagerUsdcPrice() public {
        (PriceOracleMiddlewareManager manager, ) = _managerWithBase(true);

        (uint256 usdcPrice, ) = manager.getAssetPrice(_USDC);
        (uint256 whypePrice, uint256 whypeDecimals) = manager.getAssetPrice(_WHYPE);

        assertEq(usdcPrice, 0.99e18, "manager USDC override");
        assertEq(whypeDecimals, 18, "decimals");
        assertEq(whypePrice, Math.mulDiv(68.715e18, usdcPrice, 1e18), "WHYPE = mark x manager USDC price");
        assertEq(whypePrice, 68.02785e18, "68.715 x 0.99");
    }

    /// @dev Characterization of a hazard, not a desired behaviour: when the feed is registered only in the BASE
    ///      middleware and the manager has no WHYPE source, the manager falls back to the base, the feed's msg.sender
    ///      is the base and it uses the base USDC price (1.00) while the manager prices USDC at 0.99.
    function testFallbackToBaseUsesBaseQuotePriceCharacterization() public {
        (PriceOracleMiddlewareManager manager, ) = _managerWithBase(false);

        (uint256 usdcPrice, ) = manager.getAssetPrice(_USDC);
        (uint256 whypePrice, ) = manager.getAssetPrice(_WHYPE);

        assertEq(usdcPrice, 0.99e18, "manager USDC override");
        assertEq(whypePrice, 68.715e18, "WHYPE = mark x base USDC price 1.00, not the manager's 0.99");
        assertGt(whypePrice, Math.mulDiv(68.715e18, usdcPrice, 1e18), "overstated vs the manager's USDC price");
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _harness_markPrice(uint8 szDecimals_) private view returns (uint256) {
        return _harness.markPriceWad(_PERP_INDEX, szDecimals_);
    }

    /// @dev Real `PriceOracleMiddlewareManager` with the mark feed registered as the source of WHYPE. The authority
    ///      is a mock that allows every call, so the test does not depend on role setup.
    function _managerWithWhypeFeed() private returns (PriceOracleMiddlewareManager manager) {
        address middleware = address(new MarkPriceFeedTestMiddleware());
        manager = new PriceOracleMiddlewareManager(_AUTHORITY, middleware);

        vm.mockCall(
            _AUTHORITY,
            abi.encodeWithSignature("canCall(address,address,bytes4)"),
            abi.encode(true, uint32(0))
        );
        address[] memory assets = new address[](1);
        assets[0] = _WHYPE;
        address[] memory sources = new address[](1);
        sources[0] = address(_feed);
        manager.setAssetsPriceSources(assets, sources);
    }

    /// @dev Manager with a USDC override of 0.99 in front of a base middleware pricing USDC at 1.00. The mark feed is
    ///      registered as the WHYPE source in the manager (`inManager`) or only in the base middleware.
    function _managerWithBase(
        bool inManager_
    ) private returns (PriceOracleMiddlewareManager manager, MarkPriceFeedTestBaseMiddleware base) {
        base = new MarkPriceFeedTestBaseMiddleware();
        manager = new PriceOracleMiddlewareManager(_AUTHORITY, address(base));
        vm.mockCall(
            _AUTHORITY,
            abi.encodeWithSignature("canCall(address,address,bytes4)"),
            abi.encode(true, uint32(0))
        );
        address[] memory assets = new address[](inManager_ ? 2 : 1);
        address[] memory sources = new address[](inManager_ ? 2 : 1);
        assets[0] = _USDC;
        sources[0] = address(new MarkPriceFeedFixedFeed(0.99e18));
        if (inManager_) {
            assets[1] = _WHYPE;
            sources[1] = address(_feed);
        } else {
            base.setWhypeFeed(_WHYPE, address(_feed));
        }
        manager.setAssetsPriceSources(assets, sources);
    }
}
