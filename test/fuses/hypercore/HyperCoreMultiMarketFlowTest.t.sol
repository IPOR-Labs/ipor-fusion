// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSpotSendData,
    HyperCoreSendFuseSendAssetData
} from "../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";

import {HyperCoreMultiMarketTestBase} from "./HyperCoreMultiMarketTestBase.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title HyperCoreMultiMarketFlowTest
/// @notice Full mode (CapitalFlow and PendingAction pre-hooks installed) basket flow of `HyperCoreMultiMarketOrderFuse`:
///         one vault holds positions on `xyz:NVDA`, `xyz:SOXL`, `para:TOTAL2` and the native `ETH` market at once.
/// @dev The test plays HyperCore (DA-5). Fusion valuation does not read positions: it sums
///      `accountMarginSummary(dex).accountValue` per dex plus spot USDC. After every action the test therefore sets
///      the Core state the way Core would (positions plus per-dex equity) and refreshes market 55. The expected value
///      is kept in `legs` and is always the plain sum of the legs: spot + native dex + xyz dex + para dex.
///      NAV jump breaker: the base grants keep `MaxNavJumpBps` at its default (50 percent) and `NavJumpFloorUsd6 = 0`.
///      Every equity change below is at most 6.6 percent of the stored market value, so the breaker never trips and is
///      never disabled; the largest single jump is the SOXL liquidation (800 of 12,140 USDC).
///      PnL is derived, not typed: for a position of `szi` units (10^-szDecimals coins) and a raw price change
///      `dRaw` (price scaled by 10^(6 - szDecimals)), PnL in USD6 is exactly `szi * dRaw`.
contract HyperCoreMultiMarketFlowTest is HyperCoreMultiMarketTestBase {
    address internal constant USER_2 = address(0xB0B2);

    uint64 internal constant USDC_WEI_PER_USD6 = 100;

    // Asset ids of the native ETH market (action asset == read index).
    uint32 internal constant ETH_ASSET = NATIVE_1;

    // Raw prices (price * 10^(6 - szDecimals)).
    uint64 internal constant NVDA_RAW_0 = 223970;
    uint64 internal constant NVDA_RAW_1 = 263970; // +$40 per coin
    uint64 internal constant SOXL_RAW_0 = 1436400;
    uint64 internal constant SOXL_RAW_LIQ = 1100000;
    uint64 internal constant PARA_RAW_0 = PARA_MARK_RAW; // $100
    uint64 internal constant PARA_RAW_1 = 120000; // +$20 per coin
    uint64 internal constant ETH_RAW_0 = NATIVE_1_MARK_RAW; // $200
    uint64 internal constant ETH_RAW_1 = 25000; // +$50 per coin

    // Position sizes in units of 10^-szDecimals coins.
    int64 internal constant NVDA_SZI = 10_000; // 10 coins, szDecimals 3
    int64 internal constant SOXL_SZI = 1_000; // 10 coins, szDecimals 2
    int64 internal constant PARA_SZI = -20_000; // short 20 coins, szDecimals 3
    int64 internal constant ETH_SZI = 30_000; // 3 coins, szDecimals 4
    int64 internal constant SOXL_ISOLATED_MARGIN_USD6 = 800e6;

    /// @dev Expected value of each leg in USD6, as Core holds it. `evm` is the idle USDC on the vault.
    struct Legs {
        uint256 evm;
        uint256 spot;
        uint256 native;
        uint256 xyz;
        uint256 para;
    }

    Legs internal legs;
    /// @dev Share supply tracked by the test, independent of `vault.totalSupply()`.
    uint256 internal supply;
    uint128 internal nextCloid = 1;

    function _deployOrderFuse() internal override returns (address) {
        return address(new HyperCoreMultiMarketOrderFuse(MARKET_ID));
    }

    function _useRealHooks() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();

        MarketGrant[] memory grants = new MarketGrant[](5);
        grants[0] = _plainGrant(NATIVE_0, 1_000_000e6);
        grants[1] = _plainGrant(ETH_ASSET, 1_000_000e6);
        grants[2] = _plainGrant(XYZ_NVDA_ASSET, 1_000_000e6);
        grants[3] = _plainGrant(XYZ_SOXL_ASSET, 1_000_000e6);
        grants[4] = _plainGrant(PARA_TOTAL2_ASSET, 1_000_000e6);
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6,
            100_000e6
        );
        _grant(grants, XYZ_PARA_DEX_BITMAP, extra);

        usdc.mint(TestAddresses.USER, 1_000_000e6);
        usdc.mint(USER_2, 1_000_000e6);
        vm.prank(TestAddresses.USER);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(USER_2);
        usdc.approve(address(vault), type(uint256).max);
    }

    // ---------------------------------------------------------------------
    // Tests
    // ---------------------------------------------------------------------

    function testBasketFlowNavEqualsSumOfLegsAfterEveryStep() public {
        // Step 1: user deposit, EVM -> Core, feeding of the xyz, para and native dexes.
        _fundBasket();
        uint256 user1Shares = vault.balanceOf(TestAddresses.USER);
        assertEq(_market(), 12_000e6, "step1: market == 12,000 (spot 2,500 + native 3,000 + xyz 4,000 + para 2,500)");
        assertEq(vault.totalAssets(), 20_000e6, "step1: NAV == 20,000 (8,000 idle + 12,000 on Core)");

        // Step 2: open one position on each of the four markets, each order in its own Core L1 block.
        _openNvda();
        _openSoxl();
        _openPara(true);
        _openEth();
        _assertFourPositionsHeld();
        _assertNav("step2: four legs open, collateral only, NAV unchanged");
        assertEq(vault.totalAssets(), 20_000e6, "step2: NAV still 20,000");

        // Step 3: equity moves. Marks move together with the Core oracle price (the band stays closed).
        _movePrices();
        _assertNav("step3: gain xyz, loss para, gain native");
        assertEq(_market(), 12_150e6, "step3: 12,000 + 400 - 400 + 150");
        assertEq(vault.totalAssets(), 20_150e6, "step3: NAV == 20,150");

        // Step 4a: a funding payment lands on Core and nothing refreshes the cache. The next deposit must be priced on
        // the live value, so the capital-flow pre-hook has to refresh before pricing.
        legs.xyz -= 10e6;
        _playCore();
        _nextCoreBlock();
        assertEq(_market(), 12_150e6, "step4: cache is stale before the deposit (funding not yet booked)");
        uint256 navBeforeDeposit = legs.evm + _legsMarket();
        assertEq(navBeforeDeposit, 20_140e6, "step4: live NAV == 20,150 - 10 funding");
        uint256 user2Expected = _sharesFor(5_000e6, navBeforeDeposit);
        vm.prank(USER_2);
        uint256 user2Minted = vault.deposit(5_000e6, USER_2);
        assertEq(user2Minted, user2Expected, "step4: user 2 shares computed from live NAV, supply and rounding");
        supply += user2Expected;
        legs.evm += 5_000e6;
        assertEq(vault.balanceOf(USER_2), user2Expected, "step4: user 2 balance");
        assertEq(vault.totalSupply(), supply, "step4: supply == tracked supply");
        _assertNav("step4: after the second deposit (market refreshed to the live value)");
        assertEq(vault.totalAssets(), 25_140e6, "step4: NAV == 20,140 + 5,000");

        // Step 4b: partial redemption by user 1 (a quarter of the shares), priced on the same NAV.
        uint256 redeemShares = user1Shares / 4;
        uint256 navBeforeRedeem = legs.evm + _legsMarket();
        uint256 expectedAssets = _assetsFor(redeemShares, navBeforeRedeem);
        uint256 user1UsdcBefore = usdc.balanceOf(TestAddresses.USER);
        vm.prank(TestAddresses.USER);
        uint256 redeemed = vault.redeem(redeemShares, TestAddresses.USER, TestAddresses.USER);
        assertEq(redeemed, expectedAssets, "step4: redeemed amount computed from NAV, supply and rounding");
        assertEq(usdc.balanceOf(TestAddresses.USER) - user1UsdcBefore, expectedAssets, "step4: user 1 received it");
        supply -= redeemShares;
        legs.evm -= expectedAssets;
        assertEq(vault.totalSupply(), supply, "step4: supply after the redemption");
        assertEq(vault.balanceOf(TestAddresses.USER), user1Shares - redeemShares, "step4: user 1 balance");
        _assertNav("step4: after the partial redemption");

        // Step 5a: resting GTC order on para (nothing fills) and a partial fill on NVDA (4 of 10 coins).
        uint256 navBeforeOrders = legs.evm + _legsMarket();
        uint128 restingCloid = _orderStep(PARA_TOTAL2_ASSET, false, 150e8, 5e8, false, HyperCoreLib.TIF_GTC);
        _assertNav("step5: resting order sent, value unchanged");
        _orderStep(XYZ_NVDA_ASSET, true, 270e8, 10e8, false, HyperCoreLib.TIF_IOC);
        _setPositionFull(XYZ_NVDA_INDEX, NVDA_SZI + 4_000, NVDA_RAW_1, false, 0);
        _assertNav("step5: partial fill at mark, value unchanged");
        assertEq(
            legs.evm + _legsMarket(),
            navBeforeOrders,
            "step5: NAV identical before and after resting and partial"
        );
        assertEq(core.getPosition(address(vault), XYZ_NVDA_INDEX).szi, int64(14_000), "step5: NVDA position 14 coins");

        // Step 5b: the isolated xyz:SOXL leg is liquidated: its 800 margin is lost, no other leg moves.
        uint256 navBeforeLiquidation = legs.evm + _legsMarket();
        _setPrices(XYZ_SOXL_INDEX, SOXL_RAW_LIQ, SOXL_RAW_LIQ);
        _setPositionFull(XYZ_SOXL_INDEX, 0, SOXL_RAW_LIQ, true, 0);
        legs.xyz -= uint256(uint64(SOXL_ISOLATED_MARGIN_USD6));
        _playCore();
        _refresh();
        _assertNav("step5: SOXL liquidated");
        assertEq(
            navBeforeLiquidation - (legs.evm + _legsMarket()),
            800e6,
            "step5: value fell by exactly the lost isolated margin"
        );
        assertEq(core.getPosition(address(vault), XYZ_SOXL_INDEX).szi, int64(0), "step5: SOXL closed by liquidation");
        assertTrue(core.getPosition(address(vault), XYZ_NVDA_INDEX).szi != 0, "step5: NVDA leg intact");
        assertTrue(core.getPosition(address(vault), PARA_TOTAL2_INDEX).szi != 0, "step5: para leg intact");
        assertTrue(core.getPosition(address(vault), ETH_ASSET).szi != 0, "step5: native leg intact");

        // Step 6: cancel the resting order, close the three open legs reduce-only (one order per Core block), move the
        // collateral back to spot and bridge Core -> EVM.
        _cancelByCloid(PARA_TOTAL2_ASSET, restingCloid);
        _assertNav("step6: cancel leaves value unchanged");
        _orderStep(XYZ_NVDA_ASSET, false, 200e8, 14e8, true, HyperCoreLib.TIF_IOC);
        _setPositionFull(XYZ_NVDA_INDEX, 0, NVDA_RAW_1, false, 0);
        _assertNav("step6: NVDA closed, equity stays (PnL realized)");
        _orderStep(PARA_TOTAL2_ASSET, true, 125e8, 20e8, true, HyperCoreLib.TIF_IOC);
        _setPositionFull(PARA_TOTAL2_INDEX, 0, PARA_RAW_1, false, 0);
        _assertNav("step6: para closed");
        _orderStep(ETH_ASSET, false, 240e8, 3e8, true, HyperCoreLib.TIF_IOC);
        _setPositionFull(ETH_ASSET, 0, ETH_RAW_1, false, 0);
        _assertNav("step6: native closed");
        assertEq(core.getPosition(address(vault), XYZ_NVDA_INDEX).szi, int64(0), "step6: no NVDA position");
        assertEq(core.getPosition(address(vault), PARA_TOTAL2_INDEX).szi, int64(0), "step6: no para position");
        assertEq(core.getPosition(address(vault), ETH_ASSET).szi, int64(0), "step6: no native position");

        _sendDexToSpot(XYZ_DEX, legs.xyz);
        legs.spot += legs.xyz;
        legs.xyz = 0;
        _afterCoreMove("step6: xyz collateral back on spot");
        _sendDexToSpot(PARA_DEX, legs.para);
        legs.spot += legs.para;
        legs.para = 0;
        _afterCoreMove("step6: para collateral back on spot");
        _marginNativeToSpot(legs.native);
        legs.spot += legs.native;
        legs.native = 0;
        _afterCoreMove("step6: native collateral back on spot via action 7");
        assertEq(_market(), legs.spot, "step6: only spot is left on Core");

        _bridgeAllSpotToEvm();
        // 25,000 deposited - redeemed - 660 net PnL (+400 -400 +150 -10 -800).
        assertEq(_market(), 0, "step6: nothing left on Core");
        assertEq(
            vault.totalAssets(),
            25_000e6 - 660e6 - expectedAssets,
            "step6: final NAV == deposits - redemption + net PnL"
        );
        assertEq(vault.totalAssets(), usdc.balanceOf(address(vault)), "step6: final NAV is the idle balance");
    }

    function testRejectedLegLeavesOtherLegsAndNavUnchanged() public {
        _fundBasket();
        uint256 navBefore = vault.totalAssets();
        assertEq(navBefore, 20_000e6, "NAV before the orders");

        uint256 actionsBefore = _coreWriterCallCount();
        _openNvda();
        _openSoxl();
        // Core rejects the para order: the order is sent, the Core state stays untouched.
        _orderStep(PARA_TOTAL2_ASSET, false, 99e8, 20e8, false, HyperCoreLib.TIF_IOC);
        _assertNav("para order rejected by Core, NAV unchanged");
        _openEth();
        assertEq(_coreWriterCallCount() - actionsBefore, 4, "all four orders were sent to CoreWriter");

        assertEq(core.getPosition(address(vault), XYZ_NVDA_INDEX).szi, NVDA_SZI, "NVDA filled");
        assertEq(core.getPosition(address(vault), XYZ_SOXL_INDEX).szi, SOXL_SZI, "SOXL filled");
        assertEq(core.getPosition(address(vault), ETH_ASSET).szi, ETH_SZI, "native filled");
        assertEq(core.getPosition(address(vault), PARA_TOTAL2_INDEX).szi, int64(0), "para rejected: no position");
        assertEq(vault.totalAssets(), navBefore, "NAV unchanged by the rejection and the other three fills");
        assertEq(_market(), 12_000e6, "market == sum of the legs, para leg still 2,500 collateral");

        // The rejected leg does not block the others: the next deposit is priced on the unchanged NAV.
        _nextCoreBlock();
        uint256 expected = _sharesFor(3_000e6, legs.evm + _legsMarket());
        vm.prank(USER_2);
        uint256 minted = vault.deposit(3_000e6, USER_2);
        assertEq(minted, expected, "deposit priced on the NAV with the rejected leg");
        supply += expected;
        legs.evm += 3_000e6;
        _assertNav("after the deposit");

        // The para order can be retried in a later block and then fills.
        _orderStep(PARA_TOTAL2_ASSET, false, 99e8, 20e8, false, HyperCoreLib.TIF_IOC);
        _setPositionFull(PARA_TOTAL2_INDEX, PARA_SZI, PARA_RAW_0, false, 0);
        _assertNav("para retried and filled");
        assertTrue(core.getPosition(address(vault), PARA_TOTAL2_INDEX).szi != 0, "para leg now held");
    }

    // ---------------------------------------------------------------------
    // Flow building blocks
    // ---------------------------------------------------------------------

    /// @dev User 1 deposits 20,000; 12,000 go to Core; spot is spread into xyz 4,000, para 2,500, native 3,000
    ///      (spot keeps 2,500). NAV is asserted after every step, also while a transfer is pending.
    function _fundBasket() internal {
        uint256 shares = _sharesFor(20_000e6, 0);
        vm.prank(TestAddresses.USER);
        uint256 minted = vault.deposit(20_000e6, TestAddresses.USER);
        assertEq(minted, shares, "first deposit: shares == assets * 10^offset");
        supply += shares;
        legs.evm = 20_000e6;
        _assertNav("deposit: 20,000 idle");

        // EVM -> Core: while pending the cache is S (0) + A (12,000); NAV is unchanged.
        _exec(address(depositFuse), abi.encodeCall(HyperCoreDepositFuse.enter, (_depositData(12_000e6))));
        legs.evm -= 12_000e6;
        assertEq(_market(), 12_000e6, "deposit pending: market == S + A");
        assertEq(vault.totalAssets(), 20_000e6, "deposit pending: NAV unchanged");
        legs.spot = 12_000e6;
        _afterCoreMove("deposit settled: 12,000 on spot");

        _feed(XYZ_DEX, 4_000e6);
        _feed(PARA_DEX, 2_500e6);
        _feed(HyperCoreLib.NATIVE_PERP_DEX, 3_000e6);
        assertEq(legs.spot, 2_500e6, "spot keeps 2,500");
        assertEq(vault.totalAssets(), 20_000e6, "funded: NAV 20,000");
    }

    /// @dev Spot -> dex self-send (action 13). The cache is S while pending.
    function _feed(uint32 dex_, uint256 usd6_) internal {
        _exec(
            address(sendFuse),
            abi.encodeCall(
                HyperCoreSendFuse.enterSendAsset,
                (
                    HyperCoreSendFuseSendAssetData({
                        destination: address(vault),
                        sourceDex: HyperCoreLib.SPOT_DEX,
                        destinationDex: dex_,
                        tokenIndex: HyperCoreLib.USDC_TOKEN,
                        amountWei: uint64(usd6_) * USDC_WEI_PER_USD6
                    })
                )
            )
        );
        assertEq(_market(), _legsMarket(), "feed pending: cache == S, self-move changes nothing");
        legs.spot -= usd6_;
        if (dex_ == XYZ_DEX) legs.xyz += usd6_;
        else if (dex_ == PARA_DEX) legs.para += usd6_;
        else legs.native += usd6_;
        _afterCoreMove("feed settled");
    }

    function _sendDexToSpot(uint32 dex_, uint256 usd6_) internal {
        _exec(
            address(sendFuse),
            abi.encodeCall(
                HyperCoreSendFuse.enterSendAsset,
                (
                    HyperCoreSendFuseSendAssetData({
                        destination: address(vault),
                        sourceDex: dex_,
                        destinationDex: HyperCoreLib.SPOT_DEX,
                        tokenIndex: HyperCoreLib.USDC_TOKEN,
                        amountWei: uint64(usd6_) * USDC_WEI_PER_USD6
                    })
                )
            )
        );
        assertEq(_market(), _legsMarket(), "send pending: cache == S");
    }

    function _marginNativeToSpot(uint256 usd6_) internal {
        core.setWithdrawable(address(vault), uint64(usd6_));
        _exec(
            address(marginFuse),
            abi.encodeCall(
                HyperCoreMarginFuse.enter,
                (HyperCoreMarginFuseEnterData({usd6: uint64(usd6_), toPerp: false}))
            )
        );
        assertEq(_market(), _legsMarket(), "margin pending: cache == S");
    }

    /// @dev Core -> EVM bridge of the whole spot balance: S - A = 0 while pending, then the credit lands.
    function _bridgeAllSpotToEvm() internal {
        uint256 amount = legs.spot;
        _exec(
            address(sendFuse),
            abi.encodeCall(
                HyperCoreSendFuse.enterSpotSend,
                (
                    HyperCoreSendFuseSpotSendData({
                        destination: usdcSystemAddress,
                        tokenIndex: HyperCoreLib.USDC_TOKEN,
                        amountWei: uint64(amount) * USDC_WEI_PER_USD6
                    })
                )
            )
        );
        assertEq(_market(), 0, "bridge pending: market == S - A == 0");
        assertEq(vault.totalAssets(), legs.evm, "bridge pending: NAV is the idle balance until the credit lands");
        legs.spot = 0;
        usdc.mint(address(vault), amount);
        legs.evm += amount;
        _afterCoreMove("bridge settled");
    }

    function _openNvda() internal {
        _orderStep(XYZ_NVDA_ASSET, true, 225e8, 10e8, false, HyperCoreLib.TIF_IOC);
        _setPositionFull(XYZ_NVDA_INDEX, NVDA_SZI, NVDA_RAW_0, false, 0);
    }

    function _openSoxl() internal {
        _orderStep(XYZ_SOXL_ASSET, true, 145e8, 10e8, false, HyperCoreLib.TIF_IOC);
        _setPositionFull(XYZ_SOXL_INDEX, SOXL_SZI, SOXL_RAW_0, true, SOXL_ISOLATED_MARGIN_USD6);
    }

    /// @dev Short 20 coins; with `fill_` false Core rejects the order and leaves the state untouched.
    function _openPara(bool fill_) internal {
        _orderStep(PARA_TOTAL2_ASSET, false, 99e8, 20e8, false, HyperCoreLib.TIF_IOC);
        if (fill_) _setPositionFull(PARA_TOTAL2_INDEX, PARA_SZI, PARA_RAW_0, false, 0);
    }

    function _openEth() internal {
        _orderStep(ETH_ASSET, true, 201e8, 3e8, false, HyperCoreLib.TIF_IOC);
        _setPositionFull(ETH_ASSET, ETH_SZI, ETH_RAW_0, false, 0);
    }

    /// @dev Price move of step 3. PnL in USD6 = szi * dRaw, booked into the equity of the dex of each leg.
    function _movePrices() internal {
        int256 nvdaPnl = int256(NVDA_SZI) * int256(uint256(NVDA_RAW_1 - NVDA_RAW_0));
        int256 paraPnl = int256(PARA_SZI) * int256(uint256(PARA_RAW_1 - PARA_RAW_0));
        int256 ethPnl = int256(ETH_SZI) * int256(uint256(ETH_RAW_1 - ETH_RAW_0));
        assertEq(nvdaPnl, int256(400e6), "NVDA PnL == +400");
        assertEq(paraPnl, -int256(400e6), "para PnL == -400");
        assertEq(ethPnl, int256(150e6), "native PnL == +150");

        _setPrices(XYZ_NVDA_INDEX, NVDA_RAW_1, NVDA_RAW_1);
        _setPrices(PARA_TOTAL2_INDEX, PARA_RAW_1, PARA_RAW_1);
        _setPrices(ETH_ASSET, ETH_RAW_1, ETH_RAW_1);
        legs.xyz = uint256(int256(legs.xyz) + nvdaPnl);
        legs.para = uint256(int256(legs.para) + paraPnl);
        legs.native = uint256(int256(legs.native) + ethPnl);
        _playCore();
        _refresh();
    }

    // ---------------------------------------------------------------------
    // Core simulation and assertions
    // ---------------------------------------------------------------------

    /// @dev Core state after an action: spot and per-dex equity from `legs`.
    function _playCore() internal {
        _setSpotUsdc(uint64(legs.spot) * USDC_WEI_PER_USD6);
        _setDexEquity(HyperCoreLib.NATIVE_PERP_DEX, int64(uint64(legs.native)));
        _setDexEquity(XYZ_DEX, int64(uint64(legs.xyz)));
        _setDexEquity(PARA_DEX, int64(uint64(legs.para)));
    }

    /// @dev A transfer was applied by Core: set the state, let the window and an L1 block pass, refresh.
    function _afterCoreMove(string memory label_) internal {
        _playCore();
        _settleAndRefresh();
        _assertNav(label_);
    }

    function _legsMarket() internal view returns (uint256) {
        return legs.spot + legs.native + legs.xyz + legs.para;
    }

    function _market() internal view returns (uint256) {
        return vault.totalAssetsInMarket(MARKET_ID);
    }

    /// @dev NAV invariant after every step: market 55 == sum of the legs, total == idle + market, idle == balance.
    function _assertNav(string memory label_) internal {
        uint256 expectedMarket = _legsMarket();
        assertEq(_market(), expectedMarket, string.concat(label_, " [market 55 == sum of legs]"));
        assertEq(
            vault.totalAssets(),
            legs.evm + expectedMarket,
            string.concat(label_, " [totalAssets == idle + legs]")
        );
        assertEq(usdc.balanceOf(address(vault)), legs.evm, string.concat(label_, " [idle balance]"));
        emit log_named_uint(label_, vault.totalAssets());
    }

    function _assertFourPositionsHeld() internal view {
        assertTrue(core.getPosition(address(vault), XYZ_NVDA_INDEX).szi != 0, "NVDA position held");
        assertTrue(core.getPosition(address(vault), XYZ_SOXL_INDEX).szi != 0, "SOXL position held");
        assertTrue(core.getPosition(address(vault), PARA_TOTAL2_INDEX).szi != 0, "para position held");
        assertTrue(core.getPosition(address(vault), ETH_ASSET).szi != 0, "native position held");
    }

    /// @dev Position as Core would store it. Notional is `|szi| * raw price` in USD6.
    function _setPositionFull(
        uint32 readIndex_,
        int64 szi_,
        uint64 raw_,
        bool isolated_,
        int64 isolatedRawUsd_
    ) internal {
        uint256 abs = szi_ < 0 ? uint256(uint64(-szi_)) : uint256(uint64(szi_));
        core.setPosition(
            address(vault),
            readIndex_,
            HyperCoreMockState.Position({
                szi: szi_,
                entryNtl: uint64(abs * raw_),
                isolatedRawUsd: isolatedRawUsd_,
                leverage: 10,
                isIsolated: isolated_
            })
        );
    }

    /// @dev One order in its own Core L1 block: checks the CoreWriter payload, no pending record and no state change.
    function _orderStep(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_
    ) internal returns (uint128 cloid) {
        cloid = nextCloid++;
        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        _order(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid);
        assertEq(
            _lastOrderPayload(),
            _expectedOrderPayload(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid),
            "order payload"
        );
        assertEq(_coreWriterCallCount(), callsBefore + 1, "exactly one new CoreWriter action");
        assertEq(_isPending(), false, "an order creates no pending record");
    }

    // ---------------------------------------------------------------------
    // Independent share math (OpenZeppelin virtual-share formula with the vault's decimals offset)
    // ---------------------------------------------------------------------

    function _scale() internal view returns (uint256) {
        return 10 ** (uint256(vault.decimals()) - uint256(usdc.decimals()));
    }

    /// @dev shares = floor(assets * (supply + scale) / (nav + 1)); the first deposit mints assets * scale.
    function _sharesFor(uint256 assets_, uint256 nav_) internal view returns (uint256) {
        if (supply == 0) return assets_ * _scale();
        return (assets_ * (supply + _scale())) / (nav_ + 1);
    }

    /// @dev assets = floor(shares * (nav + 1) / (supply + scale)).
    function _assetsFor(uint256 shares_, uint256 nav_) internal view returns (uint256) {
        return (shares_ * (nav_ + 1)) / (supply + _scale());
    }

    // ---------------------------------------------------------------------
    // Encoding
    // ---------------------------------------------------------------------

    function _depositData(uint256 amount_) internal pure returns (HyperCoreDepositFuseEnterData memory) {
        return HyperCoreDepositFuseEnterData({tokenIndex: HyperCoreLib.USDC_TOKEN, amount: amount_});
    }

    function _exec(address fuse_, bytes memory data_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: fuse_, data: data_});
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }
}
