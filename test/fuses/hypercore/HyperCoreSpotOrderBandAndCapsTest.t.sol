// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreSpotOrderTestBase, HyperCoreSpotOrderOracle} from "./HyperCoreSpotOrderTestBase.sol";

/// @title HyperCoreSpotOrderBandAndCapsTest
/// @notice Mock-level tests of the price band, the order notional cap and the base token balance cap of
///         `HyperCoreSpotOrderFuse` (IL-9771), each refusal asserted with its full revert data and with no new
///         CoreWriter action.
/// @dev Default fixture: WHYPE $40 and USDC $1 (8 decimals), so the reference price is `40e8` (1e8 scale) and the
///      band edges are exact integers. Band: a buy passes when `limitPx * 10_000 <= 40e8 * (10_000 + bps)`, a sell
///      when `limitPx * 10_000 >= 40e8 * (10_000 - bps)`. Notional: `ceil(sz * px / 1e10)` USD with 6 decimals, where
///      `px` is the limit for a buy and `max(limit, ceil(reference))` for a sell. Balance cap: HYPE has 8 wei
///      decimals, so one wei is `40e8 * 1e6 / 1e16 = 0.4` USD6 and `ceil((total + order wei) * 0.4)` is compared
///      with the cap. Every test funds 1000 USDC and 10 HYPE on Core unless it says otherwise.
contract HyperCoreSpotOrderBandAndCapsTest is HyperCoreSpotOrderTestBase {
    /// @dev Reference price 40 USD in the 1e8 scale divided by 1e4: the band edge for `b` bps is
    ///      `REF_PER_BPS_UNIT * (10_000 +/- b)`.
    uint64 internal constant REF_PER_BPS_UNIT = 40e8 / 10_000;

    // ---------------------------------------------------------------------
    // Local helpers
    // ---------------------------------------------------------------------

    function _fund() internal {
        _setUsdc(1_000e8);
        _setHype(10e8);
    }

    /// @dev Moves past the pending window and to a later Core block so that a second order can be admitted.
    function _nextWindow() internal {
        vm.warp(block.timestamp + DEFAULT_WINDOW);
        _nextCoreBlock();
    }

    function _refuse(bytes memory err_, bool isBuy_, uint64 limitPx_, uint64 sz_) internal {
        uint256 callsBefore = _writerCallCount();
        vm.expectRevert(err_);
        _spotOrder(isBuy_, limitPx_, sz_);
        assertEq(_writerCallCount(), callsBefore, "refused order sent no CoreWriter action");
    }

    function _admit(bool isBuy_, uint64 limitPx_, uint64 sz_) internal {
        uint256 callsBefore = _writerCallCount();
        _spotOrder(isBuy_, limitPx_, sz_);
        assertEq(_writerCallCount(), callsBefore + 1, "admitted order sent one CoreWriter action");
    }

    function _outsideBand(
        bool isBuy_,
        uint64 limitPx_,
        uint256 referencePx_,
        uint16 bps_
    ) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFusePriceOutsideBand.selector,
                isBuy_,
                limitPx_,
                referencePx_,
                bps_
            );
    }

    function _exceedsNotional(uint256 notional_, uint88 max_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseExceedsMaxNotional.selector,
                notional_,
                max_
            );
    }

    function _capExceeded(uint256 value_, uint128 cap_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapExceeded.selector,
                HYPE_TOKEN,
                value_,
                cap_
            );
    }

    function _noReferencePrice(address asset_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseReferencePriceUnavailable.selector,
                asset_
            );
    }

    function _oracleReverted(address asset_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(HyperCoreSpotOrderOracle.HyperCoreSpotOrderOracleReverted.selector, asset_);
    }

    function _setBand(uint16 bps_) internal {
        SpotGrants memory grants = _grants();
        grants.bps = bps_;
        _applyGrants(grants);
    }

    function _setMaxNotional(uint88 max_) internal {
        SpotGrants memory grants = _grants();
        grants.maxNotionalUsd6 = max_;
        _applyGrants(grants);
    }

    function _setCap(uint128 cap_) internal {
        SpotGrants memory grants = _grants();
        grants.capUsd6 = cap_;
        _applyGrants(grants);
    }

    // ---------------------------------------------------------------------
    // Price band
    // ---------------------------------------------------------------------

    function testBuyOnBandCeilingPassesAndOneUnitAboveIsRefused() public {
        _fund();
        // 100 bps: 40e8 * 10_100 / 10_000 = 4_040_000_000
        uint64 edge = REF_PER_BPS_UNIT * 10_100;
        assertEq(edge, 4_040_000_000, "derived ceiling");
        _refuse(_outsideBand(true, edge + 1, PX_40, 100), true, edge + 1, SZ_5);
        _admit(true, edge, SZ_5);
    }

    function testSellOnBandFloorPassesAndOneUnitBelowIsRefused() public {
        _fund();
        // 100 bps: 40e8 * 9_900 / 10_000 = 3_960_000_000
        uint64 edge = REF_PER_BPS_UNIT * 9_900;
        assertEq(edge, 3_960_000_000, "derived floor");
        _refuse(_outsideBand(false, edge - 1, PX_40, 100), false, edge - 1, SZ_5);
        _admit(false, edge, SZ_5);
    }

    function testBandEdgesAtOneHundredAndFiveHundredAndOneBps() public {
        _fund();
        uint16[3] memory bands = [uint16(1), uint16(100), uint16(500)];
        for (uint256 i; i < bands.length; ++i) {
            uint16 bps = bands[i];
            _setBand(bps);
            uint64 ceiling = REF_PER_BPS_UNIT * (10_000 + bps);
            uint64 floor = REF_PER_BPS_UNIT * (10_000 - bps);

            _refuse(_outsideBand(true, ceiling + 1, PX_40, bps), true, ceiling + 1, SZ_5);
            _refuse(_outsideBand(false, floor - 1, PX_40, bps), false, floor - 1, SZ_5);

            _admit(true, ceiling, SZ_5);
            _nextWindow();
            _admit(false, floor, SZ_5);
            _nextWindow();
        }
    }

    function testBandValuesZeroAndFiveHundredAndOneAreRefused() public {
        _fund();
        uint16[2] memory bands = [uint16(0), uint16(501)];
        for (uint256 i; i < bands.length; ++i) {
            _setBand(bands[i]);
            bytes memory err = abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidPriceBand.selector,
                bands[i]
            );
            _refuse(err, true, PX_40, SZ_5);
            _refuse(err, false, PX_40, SZ_5);
        }
    }

    function testBandIsOneSidedFarFromReferenceOnTheInsideSide() public {
        _fund();
        // Far below the ceiling for a buy and far above the floor for a sell: no lower and no upper bound.
        _setMaxNotional(10_000e6);
        _admit(true, 1e8, SZ_5);
        _nextWindow();
        _admit(false, 1_000e8, SZ_5);
    }

    function testUsdcPriceBelowOneMovesTheReferencePrice() public {
        _fund();
        // USDC $0.99: reference = 40 / 0.99 = 4_040_404_040.40.. -> ceil 4_040_404_041.
        // Buy ceiling (100 bps): 40e8 * 10_100 / (0.99 * 10_000) = 4_080_808_080.80.. -> 4_080_808_080 passes.
        // Sell floor: 40e8 * 9_900 / (0.99 * 10_000) = 4_000_000_000 exactly.
        uint64 buyEdge = 4_080_808_080;
        uint64 sellEdge = 4_000_000_000;

        // At USDC $1 the same limits are outside the band: ceiling 4_040_000_000, floor 3_960_000_000.
        _refuse(_outsideBand(true, buyEdge, PX_40, 100), true, buyEdge, SZ_5);

        _setUsdcPrice(0.99e8);
        _refuse(_outsideBand(true, buyEdge + 1, 4_040_404_041, 100), true, buyEdge + 1, SZ_5);
        _refuse(_outsideBand(false, sellEdge - 1, 4_040_404_041, 100), false, sellEdge - 1, SZ_5);
        _admit(true, buyEdge, SZ_5);
        _nextWindow();
        _admit(false, sellEdge, SZ_5);
    }

    function testZeroBasePriceIsRefusedForBothSides() public {
        _fund();
        oracle.setZero(address(whype), true);
        _refuse(_noReferencePrice(address(whype)), true, PX_40, SZ_5);
        _refuse(_noReferencePrice(address(whype)), false, PX_40, SZ_5);
    }

    function testZeroUsdcPriceIsRefusedForBothSides() public {
        _fund();
        oracle.setZero(address(usdc), true);
        _refuse(_noReferencePrice(address(usdc)), true, PX_40, SZ_5);
        _refuse(_noReferencePrice(address(usdc)), false, PX_40, SZ_5);
    }

    function testZeroBasePriceIsReportedBeforeZeroUsdcPrice() public {
        _fund();
        oracle.setZero(address(whype), true);
        oracle.setZero(address(usdc), true);
        _refuse(_noReferencePrice(address(whype)), true, PX_40, SZ_5);
    }

    function testOracleRevertOnBaseAssetBubblesUpWithFullData() public {
        _fund();
        oracle.setReverts(address(whype), true);
        _refuse(_oracleReverted(address(whype)), true, PX_40, SZ_5);
        _refuse(_oracleReverted(address(whype)), false, PX_40, SZ_5);
    }

    function testOracleRevertOnUsdcBubblesUpWithFullData() public {
        _fund();
        oracle.setReverts(address(usdc), true);
        _refuse(_oracleReverted(address(usdc)), true, PX_40, SZ_5);
        _refuse(_oracleReverted(address(usdc)), false, PX_40, SZ_5);
    }

    function testOrderIsAdmittedAgainOnceTheOracleRecovers() public {
        _fund();
        oracle.setZero(address(whype), true);
        _refuse(_noReferencePrice(address(whype)), true, PX_40, SZ_5);
        oracle.setZero(address(whype), false);
        _admit(true, PX_40, SZ_5);
    }

    // ---------------------------------------------------------------------
    // Notional cap
    // ---------------------------------------------------------------------

    function testBuyNotionalOnTheCapPassesAndOneUnitOverIsRefused() public {
        _fund();
        // 5 HYPE at 40 USD = 200e6 USD6 exactly.
        _setMaxNotional(200e6);
        // One price unit more: ceil(5e8 * 4_000_000_001 / 1e10) = 200_000_001.
        _refuse(_exceedsNotional(200_000_001, 200e6), true, PX_40 + 1, SZ_5);
        // One lot more at the same price: 6 HYPE = 240e6.
        _refuse(_exceedsNotional(240e6, 200e6), true, PX_40, SZ_5 + HYPE_LOT * 100);
        _admit(true, PX_40, SZ_5);
    }

    function testBuyNotionalUsesTheLimitNotTheReferencePrice() public {
        _fund();
        // Limit 39 USD: 195e6. The reference price (40) would give 200e6.
        _setMaxNotional(195e6);
        _admit(true, 39e8, SZ_5);

        _nextWindow();
        _setMaxNotional(195e6 - 1);
        _refuse(_exceedsNotional(195e6, 195e6 - 1), true, 39e8, SZ_5);
    }

    function testSellBelowReferenceUsesTheReferencePrice() public {
        _fund();
        // Limit on the band floor (39.6 USD, notional 198e6 by the limit) but the reference price is 40 USD: 200e6.
        uint64 floor = REF_PER_BPS_UNIT * 9_900;
        _setMaxNotional(200e6 - 1);
        _refuse(_exceedsNotional(200e6, 200e6 - 1), false, floor, SZ_5);
        _setMaxNotional(200e6);
        _admit(false, floor, SZ_5);
    }

    function testSellAboveReferenceUsesTheLimit() public {
        _fund();
        // Limit 41 USD above the reference: 5 * 41 = 205e6.
        _setMaxNotional(205e6 - 1);
        _refuse(_exceedsNotional(205e6, 205e6 - 1), false, 41e8, SZ_5);
        _setMaxNotional(205e6);
        _admit(false, 41e8, SZ_5);
    }

    function testSellAtTheReferencePriceUsesBoth() public {
        _fund();
        _setMaxNotional(200e6 - 1);
        _refuse(_exceedsNotional(200e6, 200e6 - 1), false, PX_40, SZ_5);
        _setMaxNotional(200e6);
        _admit(false, PX_40, SZ_5);
    }

    function testSellNotionalRoundsTheReferencePriceUp() public {
        _fund();
        // USDC $0.99: reference ceil 4_040_404_041; the floor limit 4_000_000_000 is below it.
        // Notional ceil(5e8 * 4_040_404_041 / 1e10) = ceil(202_020_202.05) = 202_020_203.
        _setUsdcPrice(0.99e8);
        uint64 sellFloor = 4_000_000_000;
        _setMaxNotional(202_020_202);
        _refuse(_exceedsNotional(202_020_203, 202_020_202), false, sellFloor, SZ_5);
        _setMaxNotional(202_020_203);
        _admit(false, sellFloor, SZ_5);
    }

    // ---------------------------------------------------------------------
    // Base token balance cap
    // ---------------------------------------------------------------------

    function testBuyOnTheBalanceCapPassesAndOneUnitOverIsRefused() public {
        _fund();
        _setSpot(HYPE_TOKEN, 0, 0);
        // 5 HYPE = 5e8 wei = 200e6 USD6.
        _setCap(200e6 - 1);
        _refuse(_capExceeded(200e6, 200e6 - 1), true, PX_40, SZ_5);
        _setCap(200e6);
        _admit(true, PX_40, SZ_5);
    }

    function testBalanceCapCountsTheExistingBaseTotalPlusTheOrder() public {
        _fund();
        // 3 HYPE already (120e6) plus the order (200e6) = 320e6.
        _setHype(3e8);
        _setCap(320e6 - 1);
        _refuse(_capExceeded(320e6, 320e6 - 1), true, PX_40, SZ_5);
        _setCap(320e6);
        _admit(true, PX_40, SZ_5);
    }

    function testBalanceCapCountsHeldBaseTokens() public {
        _fund();
        _setSpot(HYPE_TOKEN, 3e8, 3e8);
        _setCap(320e6 - 1);
        _refuse(_capExceeded(320e6, 320e6 - 1), true, PX_40, SZ_5);
        _setCap(320e6);
        _admit(true, PX_40, SZ_5);
    }

    function testBalanceCapValueRoundsUp() public {
        _fund();
        // 1 wei existing + 5e8 order = 500_000_001 wei * 0.4 = 200_000_000.4 -> 200_000_001.
        _setSpot(HYPE_TOKEN, 1, 0);
        _setCap(200_000_000);
        _refuse(_capExceeded(200_000_001, 200_000_000), true, PX_40, SZ_5);
        _setCap(200_000_001);
        _admit(true, PX_40, SZ_5);
    }

    function testBalanceCapUsesTheBaseUsdPriceOfTheOracle() public {
        _fund();
        _setSpot(HYPE_TOKEN, 0, 0);
        // HYPE at 50 USD: 5 HYPE = 250e6. The buy limit 40 USD is below the band ceiling, so it passes the band.
        _setHypePrice(50e8);
        _setCap(250e6 - 1);
        _refuse(_capExceeded(250e6, 250e6 - 1), true, PX_40, SZ_5);
        _setCap(250e6);
        _admit(true, PX_40, SZ_5);
    }

    function testBalanceCapIsIndependentOfTheUsdcPrice() public {
        _fund();
        _setSpot(HYPE_TOKEN, 0, 0);
        // USDC $0.99 moves the reference price, not the USD value of the base balance: still 200e6.
        _setUsdcPrice(0.99e8);
        _setCap(200e6 - 1);
        _refuse(_capExceeded(200e6, 200e6 - 1), true, PX_40, SZ_5);
        _setCap(200e6);
        _admit(true, PX_40, SZ_5);
    }

    function testZeroBalanceCapRefusesEveryBuyButNotASell() public {
        _fund();
        _setSpot(HYPE_TOKEN, 0, 0);
        _setCap(0);
        _refuse(_capExceeded(200e6, 0), true, PX_40, SZ_5);
        // One lot (0.01 HYPE = 1e6 wei = 400_000 USD6) is refused as well.
        _refuse(_capExceeded(400_000, 0), true, PX_40, HYPE_LOT);
        _setHype(10e8);
        _admit(false, PX_40, SZ_5);
    }

    function testBuyWithoutBalanceCapGrantIsRefusedAndSellPasses() public {
        _fund();
        _applyGrants(_grantsWithoutCap());
        _refuse(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapNotGranted.selector,
                HYPE_TOKEN
            ),
            true,
            PX_40,
            SZ_5
        );
        _admit(false, PX_40, SZ_5);
    }

    function testSellPassesWhenTheBalanceIsAboveTheCap() public {
        _fund();
        // 100 HYPE = 4000 USD against a 100 USD cap.
        _setHype(100e8);
        _setCap(100e6);
        _admit(false, PX_40, SZ_5);
    }

    function testSellPassesWithADuplicatedBalanceCapGrant() public {
        _fund();
        _applyGrants(_grants(), _words(HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, 5e6)));
        _admit(false, PX_40, SZ_5);
    }

    function testBuyRefusedWithDuplicatedBalanceCapGrant() public {
        _fund();
        bytes32 second = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, 5e6);
        _applyGrants(_grants(), _words(second));
        _refuse(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateDuplicate.selector, second),
            true,
            PX_40,
            SZ_5
        );
    }

    function testMalformedCapWordRefusesBuyButNotSell() public {
        _fund();
        // A type-9 word with a reserved bit (192) set: the strict decoder refuses it.
        bytes32 malformed = bytes32(
            uint256(HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, DEFAULT_CAP_USD6)) | (uint256(1) << 192)
        );
        _applyGrants(_grantsWithoutCap(), _words(malformed));
        _refuse(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, malformed),
            true,
            PX_40,
            SZ_5
        );
        // A sell never reads the cap.
        _admit(false, PX_40, SZ_5);
    }

    // ---------------------------------------------------------------------
    // Oracle decimals
    // ---------------------------------------------------------------------

    /// @dev Prices WHYPE and USDC with different decimals (18/6 and 6/18). The reference price is 40e8 in both, and a
    ///      swap of the two decimals in the band check would move it by 10^12 (or 10^24 against the 8/8 default), so the
    ///      band edges and the balance cap value only hold when each asset's own decimals are used.
    function testBandAndCapUseEachAssetsOwnOracleDecimals() public {
        uint256[4][2] memory configs = [[uint256(40e18), 18, uint256(1e6), 6], [uint256(40e6), 6, uint256(1e18), 18]];
        for (uint256 i; i < configs.length; ++i) {
            _setPricesWithDecimals(configs[i][0], configs[i][1], configs[i][2], configs[i][3]);
            _fund();
            _setSpot(HYPE_TOKEN, 0, 0);
            _setBand(100);

            uint64 ceiling = REF_PER_BPS_UNIT * 10_100;
            uint64 floor = REF_PER_BPS_UNIT * 9_900;
            _refuse(_outsideBand(true, ceiling + 1, 40e8, 100), true, ceiling + 1, SZ_5);
            _admit(true, ceiling, SZ_5);
            _nextWindow();
            _refuse(_outsideBand(false, floor - 1, 40e8, 100), false, floor - 1, SZ_5);
            _setHype(10e8);
            _admit(false, floor, SZ_5);
            _nextWindow();

            // Cap: 5 HYPE at 40 USD = 200e6 USD6, computed with the base price decimals only.
            _setSpot(HYPE_TOKEN, 0, 0);
            _setCap(200e6 - 1);
            _refuse(_capExceeded(200e6, 200e6 - 1), true, PX_40, SZ_5);
            _setCap(200e6);
            _admit(true, PX_40, SZ_5);
            _nextWindow();
        }
    }
}
