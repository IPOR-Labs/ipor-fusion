// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HyperCoreSpotOrderMathLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotOrderMathLib.sol";

/// @dev External wrappers, so that a library revert happens one call level below the test.
contract HyperCoreSpotOrderMathLibHarness {
    function isBuyWithinBand(
        uint64 limitPx_,
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_,
        uint256 bps_
    ) external pure returns (bool) {
        return
            HyperCoreSpotOrderMathLib.isBuyWithinBand(
                limitPx_,
                basePrice_,
                baseDecimals_,
                quotePrice_,
                quoteDecimals_,
                bps_
            );
    }

    function isSellWithinBand(
        uint64 limitPx_,
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_,
        uint256 bps_
    ) external pure returns (bool) {
        return
            HyperCoreSpotOrderMathLib.isSellWithinBand(
                limitPx_,
                basePrice_,
                baseDecimals_,
                quotePrice_,
                quoteDecimals_,
                bps_
            );
    }

    function referencePx1e8Ceil(
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 quotePrice_,
        uint256 quoteDecimals_
    ) external pure returns (uint256) {
        return HyperCoreSpotOrderMathLib.referencePx1e8Ceil(basePrice_, baseDecimals_, quotePrice_, quoteDecimals_);
    }

    function quoteWeiRequired(uint64 sz_, uint64 limitPx_, uint256 quoteWeiDecimals_) external pure returns (uint256) {
        return HyperCoreSpotOrderMathLib.quoteWeiRequired(sz_, limitPx_, quoteWeiDecimals_);
    }

    function baseWeiOf(uint64 sz_, uint256 baseWeiDecimals_) external pure returns (uint256) {
        return HyperCoreSpotOrderMathLib.baseWeiOf(sz_, baseWeiDecimals_);
    }

    function valueUsd6Ceil(
        uint256 amountWei_,
        uint256 weiDecimals_,
        uint256 price_,
        uint256 priceDecimals_
    ) external pure returns (uint256) {
        return HyperCoreSpotOrderMathLib.valueUsd6Ceil(amountWei_, weiDecimals_, price_, priceDecimals_);
    }
}

/// @notice Unit and fuzz tests of `HyperCoreSpotOrderMathLib` (IL-9771).
/// @dev Expected values come from hand-computed mainnet numbers (HYPE 61.611 USD, USDC 1.00 and 0.99, HYPE
///      szDecimals 2 and weiDecimals 8, USDC weiDecimals 8) and from formulas written independently of the library:
///      plain checked arithmetic where the products fit in uint256, and a 512-bit product built from 128-bit limbs
///      (not the library's mulmod construction) over the full uint256 price range.
contract HyperCoreSpotOrderMathLibTest is Test {
    uint256 private constant MAX_DECIMALS = 36;
    uint256 private constant BPS = 10_000;
    uint256 private constant PX_SCALE = 1e8;
    uint256 private constant LIMB_MASK = type(uint128).max;

    /// @dev HYPE oracle price 61.611 USD and USDC prices 1.00 and 0.99, 18 decimals
    uint256 private constant HYPE_PRICE_18 = 61_611e15;
    uint256 private constant USDC_PRICE_18 = 1e18;
    uint256 private constant USDC_DEPEG_PRICE_18 = 99e16;
    /// @dev The same prices with 8 and 6 decimals
    uint256 private constant HYPE_PRICE_8 = 6_161_100_000;
    uint256 private constant USDC_PRICE_8 = 1e8;
    uint256 private constant USDC_PRICE_6 = 1e6;
    uint256 private constant USDC_DEPEG_PRICE_6 = 990_000;

    /// @dev HYPE lot for szDecimals 2 in the 1e8 size scale, and the Core wei decimals of HYPE and USDC
    uint64 private constant HYPE_LOT = 1e6;
    uint256 private constant HYPE_WEI_DECIMALS = 8;
    uint256 private constant USDC_WEI_DECIMALS = 8;

    /// @dev 61.611 USDC per HYPE in the 1e8 `limitPx` scale (exact at USDC 1.00)
    uint64 private constant HYPE_REF_PX = 6_161_100_000;
    /// @dev 61.611 / 0.99 = 62.2333... USDC per HYPE, i.e. 6_223_333_333.33 in the 1e8 scale, rounded up
    uint256 private constant HYPE_REF_PX_DEPEG_CEIL = 6_223_333_334;
    uint256 private constant BAND_50_BPS = 50;

    /// @dev Inputs whose exact result floors to type(uint256).max with a non-zero remainder, so only the
    ///      rounding up overflows: `x * 1151 = 10 * (2^256 - 1) + 1` and `y * 10 = 9 * (2^256 - 1) + 5`
    uint256 private constant CEIL_OVERFLOW_AMOUNT = 0x2396215cbf46f352841d5bdb861dcdbbf0e031d22eb50bc9bb0d1f5c4d66889;
    uint256 private constant CEIL_OVERFLOW_PRICE = 1151;
    uint256 private constant CEIL_OVERFLOW_BASE_PRICE =
        0xe666666666666666666666666666666666666666666666666666666666666666;

    HyperCoreSpotOrderMathLibHarness private _math;

    function setUp() public {
        _math = new HyperCoreSpotOrderMathLibHarness();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Reference price
    // ---------------------------------------------------------------------------------------------------------------

    function testReferencePxMainnetHypeAtUsdcParIsExact() public view {
        assertEq(_math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_PRICE_18, 18), HYPE_REF_PX, "18/18 decimals");
        assertEq(_math.referencePx1e8Ceil(HYPE_PRICE_8, 8, USDC_PRICE_8, 8), HYPE_REF_PX, "8/8 decimals");
        assertEq(_math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_PRICE_8, 8), HYPE_REF_PX, "18/8 decimals");
        // quote decimals + 8 < base decimals: the nested ceiling branch
        assertEq(_math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_PRICE_6, 6), HYPE_REF_PX, "18/6 decimals");
    }

    function testReferencePxMainnetHypeAtUsdcDepegRoundsUp() public view {
        assertEq(
            _math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18),
            HYPE_REF_PX_DEPEG_CEIL,
            "mulDiv branch"
        );
        assertEq(
            _math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_6, 6),
            HYPE_REF_PX_DEPEG_CEIL,
            "nested ceiling branch"
        );
        // the exact value lies strictly between the rounded-down and the returned value
        assertLt((HYPE_REF_PX_DEPEG_CEIL - 1) * 99, uint256(HYPE_REF_PX) * 100, "floor below exact");
        assertGt(HYPE_REF_PX_DEPEG_CEIL * 99, uint256(HYPE_REF_PX) * 100, "result above exact");
    }

    function testReferencePxRoundsTinyPricesUpToOneUnit() public view {
        // 1e-18 USD per base token at 1 USD per quote token is 1e-10 in the 1e8 scale
        assertEq(_math.referencePx1e8Ceil(1, 18, USDC_PRICE_18, 18), 1, "mulDiv branch");
        assertEq(_math.referencePx1e8Ceil(1, 18, USDC_PRICE_6, 6), 1, "nested ceiling branch");
        assertEq(_math.referencePx1e8Ceil(1, 36, 1, 0), 1, "1e-36 USD per base token");
    }

    function testReferencePxAtMaxDecimals() public view {
        assertEq(_math.referencePx1e8Ceil(1e36, 36, 1e36, 36), PX_SCALE, "equal prices");
        assertEq(_math.referencePx1e8Ceil(1, 0, 1, 36), 1e44, "quote 1e-36 USD");
    }

    function testReferencePxLargestResultFitsAndOneMoreOverflows() public {
        assertEq(_math.referencePx1e8Ceil(type(uint256).max, 8, 1, 0), type(uint256).max, "largest result");

        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathOverflow.selector));
        _math.referencePx1e8Ceil(type(uint256).max, 0, 1, 36);

        // floor is exactly type(uint256).max and the remainder is 5: only the rounding up overflows
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathOverflow.selector));
        _math.referencePx1e8Ceil(CEIL_OVERFLOW_BASE_PRICE, 7, 9, 0);
    }

    function testReferencePxRevertsOnZeroPrice() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.referencePx1e8Ceil(0, 18, USDC_PRICE_18, 18);

        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.referencePx1e8Ceil(HYPE_PRICE_18, 18, 0, 18);
    }

    function testReferencePxRevertsOnDecimalsAboveMax() public {
        vm.expectRevert(_decimalsError(37));
        _math.referencePx1e8Ceil(HYPE_PRICE_18, 37, USDC_PRICE_18, 18);

        vm.expectRevert(_decimalsError(37));
        _math.referencePx1e8Ceil(HYPE_PRICE_18, 18, USDC_PRICE_18, 37);

        vm.expectRevert(_decimalsError(type(uint256).max));
        _math.referencePx1e8Ceil(HYPE_PRICE_18, type(uint256).max, USDC_PRICE_18, 18);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Price band
    // ---------------------------------------------------------------------------------------------------------------

    function testBuyBandBoundaryMainnetUsdcPar() public view {
        // ceiling 61.611 * 1.005 = 61.919055 USDC per HYPE
        assertTrue(_math.isBuyWithinBand(6_191_905_500, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "at");
        assertFalse(_math.isBuyWithinBand(6_191_905_501, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "+1");
        assertTrue(_math.isBuyWithinBand(6_191_905_500, HYPE_PRICE_8, 8, USDC_PRICE_8, 8, BAND_50_BPS), "8 dec at");
        assertFalse(_math.isBuyWithinBand(6_191_905_501, HYPE_PRICE_8, 8, USDC_PRICE_8, 8, BAND_50_BPS), "8 dec +1");
    }

    function testSellBandBoundaryMainnetUsdcPar() public view {
        // floor 61.611 * 0.995 = 61.302945 USDC per HYPE
        assertTrue(_math.isSellWithinBand(6_130_294_500, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "at");
        assertFalse(_math.isSellWithinBand(6_130_294_499, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "-1");
        assertTrue(_math.isSellWithinBand(6_130_294_500, HYPE_PRICE_8, 8, USDC_PRICE_8, 8, BAND_50_BPS), "8 dec at");
        assertFalse(_math.isSellWithinBand(6_130_294_499, HYPE_PRICE_8, 8, USDC_PRICE_8, 8, BAND_50_BPS), "8 dec -1");
    }

    function testBuyBandBoundaryMainnetUsdcDepeg() public view {
        // ceiling (61.611 / 0.99) * 1.005 = 62.5445 USDC per HYPE exactly
        assertTrue(_math.isBuyWithinBand(6_254_450_000, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, BAND_50_BPS));
        assertFalse(_math.isBuyWithinBand(6_254_450_001, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, BAND_50_BPS));
    }

    function testSellBandBoundaryMainnetUsdcDepegIsExact() public view {
        // floor (61.611 / 0.99) * 0.995 = 61.9221666... USDC per HYPE: the smallest passing limit price is 6_192_216_667
        assertTrue(_math.isSellWithinBand(6_192_216_667, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, BAND_50_BPS));
        assertFalse(_math.isSellWithinBand(6_192_216_666, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, BAND_50_BPS));
        // a floor derived from the rounded-up reference price would sit one unit higher; the check does not round
        assertEq(_ceilDiv(HYPE_REF_PX_DEPEG_CEIL * (BPS - BAND_50_BPS), BPS), 6_192_216_668, "rounded-reference floor");
    }

    function testBandIsOneSided() public view {
        assertTrue(_math.isBuyWithinBand(1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "buy far below");
        assertTrue(_math.isBuyWithinBand(0, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "buy at zero");
        assertFalse(
            _math.isBuyWithinBand(type(uint64).max, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS),
            "buy max"
        );
        assertTrue(
            _math.isSellWithinBand(type(uint64).max, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS),
            "sell max"
        );
        assertFalse(_math.isSellWithinBand(1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BAND_50_BPS), "sell far below");
    }

    function testBandWithZeroBpsIsTheExactReferencePrice() public view {
        assertTrue(_math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, 0), "buy at");
        assertFalse(_math.isBuyWithinBand(HYPE_REF_PX + 1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, 0), "buy +1");
        assertTrue(_math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, 0), "sell at");
        assertFalse(_math.isSellWithinBand(HYPE_REF_PX - 1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, 0), "sell -1");

        // a non-integer reference price (6_223_333_333.33): a buy stops at the floor, a sell starts at the ceiling
        assertTrue(_math.isBuyWithinBand(6_223_333_333, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, 0), "depeg buy");
        assertFalse(_math.isBuyWithinBand(6_223_333_334, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, 0), "depeg buy+1");
        assertTrue(_math.isSellWithinBand(6_223_333_334, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, 0), "depeg sell");
        assertFalse(
            _math.isSellWithinBand(6_223_333_333, HYPE_PRICE_18, 18, USDC_DEPEG_PRICE_18, 18, 0),
            "depeg sell-1"
        );
    }

    function testBandWithFullBps() public view {
        // a sell floor of zero accepts every price; a buy ceiling is twice the reference price
        assertTrue(_math.isSellWithinBand(0, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS), "sell at zero");
        assertTrue(_math.isSellWithinBand(1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS), "sell at one");
        assertTrue(_math.isBuyWithinBand(2 * HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS), "buy at");
        assertFalse(_math.isBuyWithinBand(2 * HYPE_REF_PX + 1, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS), "buy +1");
    }

    function testBandAcceptsExtremePricesWithoutOverflow() public view {
        uint256 max = type(uint256).max;
        // equal extreme prices at 36 decimals: reference price 1e8
        assertTrue(_math.isBuyWithinBand(1e8, max, 36, max, 36, 0), "equal buy at");
        assertFalse(_math.isBuyWithinBand(1e8 + 1, max, 36, max, 36, 0), "equal buy +1");
        assertTrue(_math.isSellWithinBand(1e8, max, 36, max, 36, 0), "equal sell at");
        assertFalse(_math.isSellWithinBand(1e8 - 1, max, 36, max, 36, 0), "equal sell -1");
        // huge reference price: every uint64 buy passes, no uint64 sell does
        assertTrue(_math.isBuyWithinBand(type(uint64).max, max, 0, 1, 36, 0), "huge buy");
        assertFalse(_math.isSellWithinBand(type(uint64).max, max, 0, 1, 36, 0), "huge sell");
        // tiny reference price: only a zero buy passes, any non-zero sell passes
        assertTrue(_math.isBuyWithinBand(0, 1, 36, max, 0, 0), "tiny buy zero");
        assertFalse(_math.isBuyWithinBand(1, 1, 36, max, 0, 0), "tiny buy one");
        assertFalse(_math.isSellWithinBand(0, 1, 36, max, 0, 0), "tiny sell zero");
        assertTrue(_math.isSellWithinBand(1, 1, 36, max, 0, 0), "tiny sell one");
    }

    function testBandRevertsAboveFullBps() public {
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathInvalidBps.selector,
            BPS + 1
        );
        vm.expectRevert(expected);
        _math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS + 1);
        vm.expectRevert(expected);
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, BPS + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathInvalidBps.selector,
                type(uint256).max
            )
        );
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 18, type(uint256).max);
    }

    function testBandRevertsOnZeroPrice() public {
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector
        );
        vm.expectRevert(expected);
        _math.isBuyWithinBand(HYPE_REF_PX, 0, 18, USDC_PRICE_18, 18, BAND_50_BPS);
        vm.expectRevert(expected);
        _math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, 0, 18, BAND_50_BPS);
        vm.expectRevert(expected);
        _math.isSellWithinBand(HYPE_REF_PX, 0, 18, USDC_PRICE_18, 18, BAND_50_BPS);
        vm.expectRevert(expected);
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, 0, 18, BAND_50_BPS);
    }

    function testBandRevertsOnDecimalsAboveMax() public {
        vm.expectRevert(_decimalsError(37));
        _math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 37, USDC_PRICE_18, 18, BAND_50_BPS);
        vm.expectRevert(_decimalsError(37));
        _math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 37, BAND_50_BPS);
        vm.expectRevert(_decimalsError(255));
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 255, USDC_PRICE_18, 18, BAND_50_BPS);
        vm.expectRevert(_decimalsError(37));
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 37, BAND_50_BPS);
    }

    function testBandCheckOrder() public {
        // base price, base decimals, quote price, quote decimals, band
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.isBuyWithinBand(HYPE_REF_PX, 0, 99, 0, 99, BPS + 1);
        vm.expectRevert(_decimalsError(99));
        _math.isBuyWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 99, 0, 98, BPS + 1);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, 0, 98, BPS + 1);
        vm.expectRevert(_decimalsError(98));
        _math.isSellWithinBand(HYPE_REF_PX, HYPE_PRICE_18, 18, USDC_PRICE_18, 98, BPS + 1);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Required balances
    // ---------------------------------------------------------------------------------------------------------------

    function testQuoteWeiRequiredMainnet() public view {
        // 1.5 HYPE at 61.919055 USDC = 92.8785825 USDC, 8 Core wei decimals
        assertEq(_math.quoteWeiRequired(150_000_000, 6_191_905_500, USDC_WEI_DECIMALS), 9_287_858_250, "exact");
        // one lot (0.01 HYPE) at 61.91905501 USDC = 0.6191905501 USDC = 61_919_055.01 wei, rounded up
        assertEq(_math.quoteWeiRequired(HYPE_LOT, 6_191_905_501, USDC_WEI_DECIMALS), 61_919_056, "rounded up");
        assertEq(_math.quoteWeiRequired(1, 1, USDC_WEI_DECIMALS), 1, "dust rounds up to one wei");
        assertEq(_math.quoteWeiRequired(0, HYPE_REF_PX, USDC_WEI_DECIMALS), 0, "zero size");
        assertEq(_math.quoteWeiRequired(1e8, 1e8, 0), 1, "one token at one, zero wei decimals");
    }

    function testQuoteWeiRequiredLargestInputsDoNotOverflow() public view {
        uint256 max64 = type(uint64).max;
        assertEq(_math.quoteWeiRequired(type(uint64).max, type(uint64).max, MAX_DECIMALS), max64 * max64 * 1e20);
    }

    function testQuoteWeiRequiredRevertsOnDecimalsAboveMax() public {
        vm.expectRevert(_decimalsError(37));
        _math.quoteWeiRequired(150_000_000, HYPE_REF_PX, 37);
    }

    function testBaseWeiOfMainnet() public view {
        assertEq(_math.baseWeiOf(150_000_000, HYPE_WEI_DECIMALS), 150_000_000, "1.5 HYPE");
        assertEq(_math.baseWeiOf(HYPE_LOT, HYPE_WEI_DECIMALS), 1e6, "one lot");
        assertEq(_math.baseWeiOf(150, 6), 2, "1.5 wei rounded up");
        assertEq(_math.baseWeiOf(1, 0), 1, "dust rounds up to one wei");
        assertEq(_math.baseWeiOf(0, HYPE_WEI_DECIMALS), 0, "zero size");
        assertEq(_math.baseWeiOf(1e8, 18), 1e18, "18 wei decimals");
    }

    function testBaseWeiOfLargestInputsDoNotOverflow() public view {
        uint256 max64 = type(uint64).max;
        assertEq(_math.baseWeiOf(type(uint64).max, MAX_DECIMALS), max64 * 1e28);
    }

    function testBaseWeiOfRevertsOnDecimalsAboveMax() public {
        vm.expectRevert(_decimalsError(37));
        _math.baseWeiOf(150_000_000, 37);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // USD value
    // ---------------------------------------------------------------------------------------------------------------

    function testValueUsd6CeilMainnet() public view {
        // 1.5 HYPE at 61.611 USD = 92.4165 USD
        assertEq(_math.valueUsd6Ceil(150_000_000, HYPE_WEI_DECIMALS, HYPE_PRICE_18, 18), 92_416_500, "1.5 HYPE");
        assertEq(_math.valueUsd6Ceil(150_000_000, HYPE_WEI_DECIMALS, HYPE_PRICE_8, 8), 92_416_500, "8 dec price");
        // 1 wei of HYPE = 0.00000061611 USD, rounded up to 0.000001
        assertEq(_math.valueUsd6Ceil(1, HYPE_WEI_DECIMALS, HYPE_PRICE_18, 18), 1, "one wei");
        assertEq(_math.valueUsd6Ceil(0, HYPE_WEI_DECIMALS, HYPE_PRICE_18, 18), 0, "zero amount");
        // 92.8785825 USDC at 0.99 USD = 91.949796675 USD, rounded up
        assertEq(
            _math.valueUsd6Ceil(9_287_858_250, USDC_WEI_DECIMALS, USDC_DEPEG_PRICE_18, 18),
            91_949_797,
            "depegged USDC"
        );
        // wei decimals + price decimals below 6: 0.05 token at 0.3 USD = 0.015 USD
        assertEq(_math.valueUsd6Ceil(5, 2, 3, 1), 15_000, "scale up");
        assertEq(_math.valueUsd6Ceil(1, 0, 1, 0), 1e6, "one whole token at one USD");
    }

    function testValueUsd6CeilLargestResultFitsAndOneMoreOverflows() public {
        uint256 max = type(uint256).max;
        assertEq(_math.valueUsd6Ceil(max, 6, 1, 0), max, "largest result");

        bytes memory overflow = abi.encodeWithSelector(
            HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathOverflow.selector
        );
        vm.expectRevert(overflow);
        _math.valueUsd6Ceil(max, 6, max, 0);
        // decimals below 6: the product overflows
        vm.expectRevert(overflow);
        _math.valueUsd6Ceil(max, 0, 2, 0);
        // decimals below 6: the product fits, the scaling by 1e6 overflows
        vm.expectRevert(overflow);
        _math.valueUsd6Ceil(max, 0, 1, 0);
        // floor is exactly type(uint256).max and the remainder is 1: only the rounding up overflows
        vm.expectRevert(overflow);
        _math.valueUsd6Ceil(CEIL_OVERFLOW_AMOUNT, 7, CEIL_OVERFLOW_PRICE, 0);
    }

    function testValueUsd6CeilRevertsOnZeroPriceAndDecimalsAboveMax() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.valueUsd6Ceil(150_000_000, HYPE_WEI_DECIMALS, 0, 18);
        // a zero amount still needs a price
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.valueUsd6Ceil(0, HYPE_WEI_DECIMALS, 0, 18);

        vm.expectRevert(_decimalsError(37));
        _math.valueUsd6Ceil(150_000_000, 37, HYPE_PRICE_18, 18);
        vm.expectRevert(_decimalsError(37));
        _math.valueUsd6Ceil(150_000_000, HYPE_WEI_DECIMALS, HYPE_PRICE_18, 37);

        // check order: wei decimals, price, price decimals
        vm.expectRevert(_decimalsError(40));
        _math.valueUsd6Ceil(150_000_000, 40, 0, 41);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathZeroPrice.selector));
        _math.valueUsd6Ceil(150_000_000, HYPE_WEI_DECIMALS, 0, 41);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Fuzz: band
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Inputs of one band check, kept in memory to stay below the stack limit without via-IR.
    struct Band {
        uint64 limitPx;
        uint256 basePrice;
        uint256 baseDecimals;
        uint256 quotePrice;
        uint256 quoteDecimals;
        uint256 bps;
    }

    /// @dev Inputs of one USD valuation.
    struct Value {
        uint256 amountWei;
        uint256 weiDecimals;
        uint256 price;
        uint256 priceDecimals;
    }

    /// @dev A 512-bit unsigned integer `high * 2^256 + low`.
    struct Wide {
        uint256 high;
        uint256 low;
    }

    /// @dev Full uint64 limit price, prices below 2^96 and decimals 6, 8 or 18, against plain checked arithmetic
    ///      (every product fits in uint256 in this range).
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBandMatchesCheckedFormula(
        uint64 limitPx_,
        uint96 basePrice_,
        uint96 quotePrice_,
        uint256 decimalsSeed_,
        uint256 bps_
    ) public view {
        Band memory band = Band({
            limitPx: limitPx_,
            basePrice: bound(uint256(basePrice_), 1, type(uint96).max),
            baseDecimals: _mainnetDecimals(decimalsSeed_),
            quotePrice: bound(uint256(quotePrice_), 1, type(uint96).max),
            quoteDecimals: _mainnetDecimals(decimalsSeed_ >> 128),
            bps: bound(bps_, 0, BPS)
        });

        uint256 limitSide = uint256(band.limitPx) * band.quotePrice * 10 ** band.baseDecimals * BPS;
        uint256 referenceUnit = band.basePrice * 10 ** band.quoteDecimals * PX_SCALE;

        assertEq(_buyAt(band), limitSide <= referenceUnit * (BPS + band.bps), "buy");
        assertEq(_sellAt(band), limitSide >= referenceUnit * (BPS - band.bps), "sell");
    }

    /// @dev Full uint64 limit price, full uint256 prices and decimals 0 to 36, against a 512-bit product built from
    ///      128-bit limbs.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBandMatchesWideFormula(
        uint64 limitPx_,
        uint256 basePrice_,
        uint256 quotePrice_,
        uint256 decimalsSeed_,
        uint256 bps_
    ) public view {
        Band memory band = Band({
            limitPx: limitPx_,
            basePrice: bound(basePrice_, 1, type(uint256).max),
            baseDecimals: decimalsSeed_ % (MAX_DECIMALS + 1),
            quotePrice: bound(quotePrice_, 1, type(uint256).max),
            quoteDecimals: (decimalsSeed_ >> 128) % (MAX_DECIMALS + 1),
            bps: bound(bps_, 0, BPS)
        });

        Wide memory limitSide = _wideMul(uint256(band.limitPx) * 10 ** band.baseDecimals * BPS, band.quotePrice);
        Wide memory buyCeiling = _wideMul(band.basePrice, 10 ** band.quoteDecimals * PX_SCALE * (BPS + band.bps));
        Wide memory sellFloor = _wideMul(band.basePrice, 10 ** band.quoteDecimals * PX_SCALE * (BPS - band.bps));

        assertEq(_buyAt(band), _wideLte(limitSide, buyCeiling), "buy");
        assertEq(_sellAt(band), _wideLte(sellFloor, limitSide), "sell");
    }

    /// @dev The buy ceiling and the sell floor computed independently (floor and ceiling division of the exact
    ///      cross products) pass, and one `limitPx` unit beyond them fails.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBandBoundaryIsExactToOneUnit(
        uint256 basePriceSeed_,
        uint256 quotePriceSeed_,
        uint256 decimalsSeed_,
        uint256 bps_
    ) public view {
        Band memory band = _realisticBand(basePriceSeed_, quotePriceSeed_, decimalsSeed_, bps_);
        uint256 unit = band.quotePrice * 10 ** band.baseDecimals * BPS;
        uint256 referenceUnit = band.basePrice * 10 ** band.quoteDecimals * PX_SCALE;
        uint256 buyCeiling = (referenceUnit * (BPS + band.bps)) / unit;
        uint256 sellFloor = _ceilDiv(referenceUnit * (BPS - band.bps), unit);
        assertLt(buyCeiling, type(uint64).max, "ceiling in range");

        band.limitPx = uint64(buyCeiling);
        assertTrue(_buyAt(band), "buy at the ceiling");
        band.limitPx = uint64(buyCeiling + 1);
        assertFalse(_buyAt(band), "buy one unit above");
        band.limitPx = uint64(sellFloor);
        assertTrue(_sellAt(band), "sell at the floor");
        if (sellFloor > 0) {
            band.limitPx = uint64(sellFloor - 1);
            assertFalse(_sellAt(band), "sell one unit below");
        }
    }

    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBandIsMonotonicInLimitPx(
        uint256 basePriceSeed_,
        uint256 quotePriceSeed_,
        uint256 decimalsSeed_,
        uint256 bps_,
        uint256 lowSeed_,
        uint256 highSeed_
    ) public view {
        Band memory band = _realisticBand(basePriceSeed_, quotePriceSeed_, decimalsSeed_, bps_);
        // limit prices spread around the band edges
        uint256 span = _limitSpan(band);
        uint64 low = uint64(bound(lowSeed_, 0, span));
        uint64 high = uint64(bound(highSeed_, low, span));

        band.limitPx = high;
        bool buyAtHigh = _buyAt(band);
        bool sellAtHigh = _sellAt(band);
        band.limitPx = low;
        if (buyAtHigh) {
            assertTrue(_buyAt(band), "a buy passing at a price passes below it");
        }
        if (_sellAt(band)) {
            assertTrue(sellAtHigh, "a sell passing at a price passes above it");
        }
    }

    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBandIsMonotonicInBps(
        uint256 basePriceSeed_,
        uint256 quotePriceSeed_,
        uint256 decimalsSeed_,
        uint256 limitSeed_,
        uint256 lowBps_,
        uint256 highBps_
    ) public view {
        Band memory band = _realisticBand(basePriceSeed_, quotePriceSeed_, decimalsSeed_, lowBps_);
        band.limitPx = uint64(bound(limitSeed_, 0, _limitSpan(band)));
        uint256 highBps = bound(highBps_, band.bps, BPS);

        bool buyAtLowBps = _buyAt(band);
        bool sellAtLowBps = _sellAt(band);
        band.bps = highBps;
        if (buyAtLowBps) {
            assertTrue(_buyAt(band), "a wider band keeps a passing buy");
        }
        if (sellAtLowBps) {
            assertTrue(_sellAt(band), "a wider band keeps a passing sell");
        }
    }

    /// @dev With a zero band a sell passes exactly from the rounded-up reference price on, which ties the band
    ///      check to `referencePx1e8Ceil`.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzZeroBpsSellFloorIsTheReferencePxCeil(
        uint256 basePriceSeed_,
        uint256 quotePriceSeed_,
        uint256 decimalsSeed_,
        uint256 limitSeed_
    ) public view {
        Band memory band = _realisticBand(basePriceSeed_, quotePriceSeed_, decimalsSeed_, 0);
        uint256 referencePx = _math.referencePx1e8Ceil(
            band.basePrice,
            band.baseDecimals,
            band.quotePrice,
            band.quoteDecimals
        );
        band.limitPx = uint64(bound(limitSeed_, 0, 2 * referencePx + 2));

        assertEq(_sellAt(band), band.limitPx >= referencePx);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Fuzz: reference price, required balances, USD value
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev The result is the exact ceiling `r` with `(r - 1) * den < num <= r * den`, checked with the limb-based
    ///      512-bit product; when the exact ceiling exceeds uint256 the call reverts with the overflow error.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzReferencePxIsExactCeiling(uint256 basePrice_, uint128 quotePrice_, uint256 decimalsSeed_) public {
        uint256 basePrice = bound(basePrice_, 1, type(uint256).max);
        uint256 quotePrice = bound(uint256(quotePrice_), 1, type(uint128).max);
        uint256 baseDecimals = _decimals(decimalsSeed_);
        uint256 quoteDecimals = _decimals(uint256(keccak256(abi.encode(decimalsSeed_))));

        // num = basePrice * 10^(quoteDecimals + 8) in 512 bits; den = quotePrice * 10^baseDecimals < 2^248
        Wide memory num = _wideMul(basePrice, 10 ** (quoteDecimals + 8));
        uint256 den = quotePrice * 10 ** baseDecimals;

        if (_wideLt(_wideMul(type(uint256).max, den), num)) {
            vm.expectRevert(_overflowError());
            _math.referencePx1e8Ceil(basePrice, baseDecimals, quotePrice, quoteDecimals);
            return;
        }

        uint256 result = _math.referencePx1e8Ceil(basePrice, baseDecimals, quotePrice, quoteDecimals);
        assertGt(result, 0, "positive");
        assertTrue(_wideLte(num, _wideMul(result, den)), "never below the exact price");
        assertTrue(_wideLt(_wideMul(result - 1, den), num), "less than one unit above");
    }

    /// @dev Full uint64 size and limit price, decimals 6, 8 or 18 for half of the runs and 0 to 36 for the rest.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzQuoteWeiRequiredMatchesSecondFormula(
        uint64 sz_,
        uint64 limitPx_,
        uint256 decimalsSeed_
    ) public view {
        uint256 weiDecimals = _decimals(decimalsSeed_);
        uint256 product = uint256(sz_) * limitPx_;
        uint256 expected;
        if (weiDecimals >= 16) {
            expected = product * 10 ** (weiDecimals - 16);
        } else {
            uint256 divisor = 10 ** (16 - weiDecimals);
            expected = product / divisor + (product % divisor == 0 ? 0 : 1);
        }

        uint256 result = _math.quoteWeiRequired(sz_, limitPx_, weiDecimals);
        assertEq(result, expected, "second formula");
        // never below the exact amount, less than one wei above it
        uint256 exactScaled = product * 10 ** weiDecimals;
        assertGe(result * 1e16, exactScaled, "never rounded down");
        if (result > 0) {
            assertLt((result - 1) * 1e16, exactScaled, "less than one wei above");
        }
    }

    /// @dev Full uint64 size, decimals 6, 8 or 18 for half of the runs and 0 to 36 for the rest.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzBaseWeiOfMatchesSecondFormula(uint64 sz_, uint256 decimalsSeed_) public view {
        uint256 weiDecimals = _decimals(decimalsSeed_);
        uint256 expected;
        if (weiDecimals >= 8) {
            expected = uint256(sz_) * 10 ** (weiDecimals - 8);
        } else {
            uint256 divisor = 10 ** (8 - weiDecimals);
            expected = uint256(sz_) / divisor + (uint256(sz_) % divisor == 0 ? 0 : 1);
        }

        uint256 result = _math.baseWeiOf(sz_, weiDecimals);
        assertEq(result, expected, "second formula");
        uint256 exactScaled = uint256(sz_) * 10 ** weiDecimals;
        assertGe(result * PX_SCALE, exactScaled, "never rounded down");
        if (result > 0) {
            assertLt((result - 1) * PX_SCALE, exactScaled, "less than one wei above");
        }
    }

    /// @dev Amounts and prices below 2^128 (the product fits in uint256), against a second formula.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzValueUsd6CeilMatchesSecondFormula(
        uint128 amountWei_,
        uint128 price_,
        uint256 decimalsSeed_
    ) public {
        Value memory value = Value({
            amountWei: amountWei_,
            weiDecimals: _decimals(decimalsSeed_),
            price: bound(uint256(price_), 1, type(uint128).max),
            priceDecimals: _decimals(uint256(keccak256(abi.encode(decimalsSeed_))))
        });
        uint256 product = value.amountWei * value.price;
        uint256 decimals = value.weiDecimals + value.priceDecimals;

        if (decimals < 6) {
            uint256 factor = 10 ** (6 - decimals);
            if (product > type(uint256).max / factor) {
                vm.expectRevert(_overflowError());
                _valueOf(value);
                return;
            }
            assertEq(_valueOf(value), product * factor, "scaled up");
            return;
        }

        uint256 divisor = 10 ** (decimals - 6);
        assertEq(_valueOf(value), product / divisor + (product % divisor == 0 ? 0 : 1), "rounded up");
    }

    /// @dev Full uint256 amounts and prices: the result is the exact ceiling, checked with the limb-based
    ///      512-bit product, or the call reverts with the overflow error when the exact ceiling exceeds uint256.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzzValueUsd6CeilIsExactCeilingOverFullRange(
        uint256 amountWei_,
        uint256 price_,
        uint256 decimalsSeed_
    ) public {
        Value memory value = Value({
            amountWei: amountWei_,
            weiDecimals: _decimals(decimalsSeed_),
            price: bound(price_, 1, type(uint256).max),
            priceDecimals: _decimals(uint256(keccak256(abi.encode(decimalsSeed_))))
        });
        uint256 decimals = value.weiDecimals + value.priceDecimals;
        Wide memory product = _wideMul(value.amountWei, value.price);

        if (decimals < 6) {
            uint256 factor = 10 ** (6 - decimals);
            if (product.high != 0 || product.low > type(uint256).max / factor) {
                vm.expectRevert(_overflowError());
                _valueOf(value);
                return;
            }
            assertEq(_valueOf(value), product.low * factor, "scaled up");
            return;
        }

        uint256 divisor = 10 ** (decimals - 6);
        if (_wideLt(_wideMul(type(uint256).max, divisor), product)) {
            vm.expectRevert(_overflowError());
            _valueOf(value);
            return;
        }

        uint256 result = _valueOf(value);
        assertTrue(_wideLte(product, _wideMul(result, divisor)), "never below the exact value");
        if (result > 0) {
            assertTrue(_wideLt(_wideMul(result - 1, divisor), product), "less than one unit above");
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _buyAt(Band memory band_) private view returns (bool) {
        return
            _math.isBuyWithinBand(
                band_.limitPx,
                band_.basePrice,
                band_.baseDecimals,
                band_.quotePrice,
                band_.quoteDecimals,
                band_.bps
            );
    }

    function _sellAt(Band memory band_) private view returns (bool) {
        return
            _math.isSellWithinBand(
                band_.limitPx,
                band_.basePrice,
                band_.baseDecimals,
                band_.quotePrice,
                band_.quoteDecimals,
                band_.bps
            );
    }

    function _valueOf(Value memory value_) private view returns (uint256) {
        return _math.valueUsd6Ceil(value_.amountWei, value_.weiDecimals, value_.price, value_.priceDecimals);
    }

    /// @dev Oracle-like prices: base token up to 1e9 USD, quote token between 0.5 and 2 USD, decimals 6, 8 or 18.
    ///      The reference price is then at most 2e17 in the 1e8 scale, and every product here fits in uint256.
    function _realisticBand(
        uint256 basePriceSeed_,
        uint256 quotePriceSeed_,
        uint256 decimalsSeed_,
        uint256 bps_
    ) private pure returns (Band memory band) {
        band.baseDecimals = _mainnetDecimals(decimalsSeed_);
        band.quoteDecimals = _mainnetDecimals(decimalsSeed_ >> 128);
        band.basePrice = bound(basePriceSeed_, 1, 10 ** band.baseDecimals * 1e9);
        band.quotePrice = bound(quotePriceSeed_, 10 ** band.quoteDecimals / 2, 2 * 10 ** band.quoteDecimals);
        band.bps = bound(bps_, 0, BPS);
    }

    /// @dev Upper end of the limit prices tried around the band edges: twice the reference price plus two units
    function _limitSpan(Band memory band_) private view returns (uint256) {
        return
            2 * _math.referencePx1e8Ceil(band_.basePrice, band_.baseDecimals, band_.quotePrice, band_.quoteDecimals) +
            2;
    }

    /// @dev 6, 8 or 18 decimals
    function _mainnetDecimals(uint256 seed_) private pure returns (uint256) {
        uint256 pick = seed_ % 3;
        return
            pick == 0
                ? 6
                : pick == 1
                    ? 8
                    : 18;
    }

    /// @dev Half of the seeds give 6, 8 or 18 decimals, the other half any value from 0 to 36.
    function _decimals(uint256 seed_) private pure returns (uint256) {
        if ((seed_ >> 128) % 2 == 0) {
            return _mainnetDecimals(seed_);
        }
        return seed_ % (MAX_DECIMALS + 1);
    }

    function _decimalsError(uint256 decimals_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathDecimalsOutOfRange.selector,
                decimals_
            );
    }

    function _overflowError() private pure returns (bytes memory) {
        return abi.encodeWithSelector(HyperCoreSpotOrderMathLib.HyperCoreSpotOrderMathOverflow.selector);
    }

    function _ceilDiv(uint256 numerator_, uint256 denominator_) private pure returns (uint256) {
        return numerator_ / denominator_ + (numerator_ % denominator_ == 0 ? 0 : 1);
    }

    /// @dev Schoolbook 512-bit product from 128-bit limbs, written independently of the library's mulmod
    ///      construction: `a * b = high * 2^256 + low`.
    function _wideMul(uint256 a_, uint256 b_) private pure returns (Wide memory product) {
        uint256 a0 = a_ & LIMB_MASK;
        uint256 a1 = a_ >> 128;
        uint256 b0 = b_ & LIMB_MASK;
        uint256 b1 = b_ >> 128;
        uint256 low0 = a0 * b0;
        uint256 cross0 = a0 * b1;
        uint256 cross1 = a1 * b0;
        // middle column: below 3 * 2^128, so it cannot overflow
        uint256 middle = (low0 >> 128) + (cross0 & LIMB_MASK) + (cross1 & LIMB_MASK);
        product.low = (middle << 128) | (low0 & LIMB_MASK);
        product.high = a1 * b1 + (cross0 >> 128) + (cross1 >> 128) + (middle >> 128);
    }

    function _wideLt(Wide memory a_, Wide memory b_) private pure returns (bool) {
        return a_.high < b_.high || (a_.high == b_.high && a_.low < b_.low);
    }

    function _wideLte(Wide memory a_, Wide memory b_) private pure returns (bool) {
        return a_.high < b_.high || (a_.high == b_.high && a_.low <= b_.low);
    }
}
