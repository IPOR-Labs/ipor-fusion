// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PriceOracleMiddlewareManager} from "../../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {FeeAccount} from "../../../../contracts/managers/fee/FeeAccount.sol";
import {HyperCoreValuationLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {HyperCoreReferencePriceGateLib} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperlendPositionLib} from "../../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreHyperlendHedgeForkBase, HyperCoreHedgeControlPriceFeed} from "./HyperCoreHyperlendHedgeForkBase.sol";

/// @title HyperCoreHyperlendHedgeForkTest
/// @notice IL-9777 acceptance test of the hedged strategy vault on a HyperEVM fork: equal long (WHYPE on the real
///         Hyperlend pool, priced by the perp mark feed through a real PriceOracleMiddlewareManager) and short (HYPE
///         perp 159 on mocked HyperCore precompiles). The vault value must not move with the HYPE price or with the
///         mark premium, because both legs are priced with the same mark in the same transaction.
contract HyperCoreHyperlendHedgeForkTest is HyperCoreHyperlendHedgeForkBase {
    uint256 internal constant HYPE_LONG_USD6_AT_BASE = HYPE_COUNT * BASE_PRICE_RAW * USD6_PER_HYPE_PER_RAW;

    /// @dev Own fork block offset (plan DA-15): T13 = 30
    function _forkBlock() internal pure override returns (uint256) {
        return 30;
    }

    // ------------------------------------------------------------------ configuration

    function testVaultPricesWhypeThroughTheManagerWithTheMarkFeed() public view {
        assertEq(PlasmaVaultGovernance(address(vault)).getPriceOracleMiddleware(), address(priceManager));
        assertEq(priceManager.getSourceOfAssetPrice(C.WHYPE), address(markFeed));
        assertEq(priceManager.getSourceOfAssetPrice(C.USDC), FIXED_USD_FEED);

        (uint256 whypePrice, uint256 whypeDecimals) = priceManager.getAssetPrice(C.WHYPE);
        assertEq(whypeDecimals, 18);
        assertEq(whypePrice, BASE_PRICE_RAW * 1e14, "WHYPE priced at the raw mark x 10^(12 + szDecimals)");
        (uint256 usdcPrice, uint256 usdcDecimals) = priceManager.getAssetPrice(C.USDC);
        assertEq(usdcDecimals, 18);
        assertEq(usdcPrice, 1e18);

        // the hedge was opened without moving the vault value
        assertApproxEqAbs(baseNav, VAULT_CAPITAL, NAV_TOLERANCE, "hedge opened at par");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            HYPE_LONG_USD6_AT_BASE - DEBT_USDC,
            NAV_TOLERANCE
        );
        assertApproxEqAbs(vault.totalAssetsInMarket(CORE_MARKET_ID), CORE_MARGIN_USD6, NAV_TOLERANCE);
        assertEq(_usdcBalance(), VAULT_CAPITAL - CORE_MARGIN_USD6 - HYPE_LONG_USD6_AT_BASE + DEBT_USDC);
    }

    // ------------------------------------------------------------------ real USDC debt on Hyperlend

    /// @notice IL-9777 CR B1: the fixture holds a real USDC loan on Hyperlend, opened through `HyperlendBorrowFuse`
    ///         against the WHYPE collateral (about 30% LTV), and market 63 stores collateral minus debt
    function testFixtureHoldsARealUsdcLoanOnHyperlend() public view {
        assertGt(_debt(C.USDC), 0, "the fixture holds USDC debt on Hyperlend");
        assertApproxEqAbs(_debt(C.USDC), DEBT_USDC, ROUNDING_TOLERANCE, "debt is about 30% of the long notional");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE is enabled as collateral");
        assertApproxEqAbs(_supplied(C.WHYPE), HYPE_WEI, ROUNDING_TOLERANCE, "all WHYPE is supplied");
        assertEq(_supplied(C.USDC), 0, "no USDC supply: the borrow proceeds stay in the vault wallet");
        // proceeds are idle USDC: equity left after the margin and the long, plus the loan
        assertEq(_usdcBalance(), VAULT_CAPITAL - CORE_MARGIN_USD6 - HYPE_LONG_USD6_AT_BASE + DEBT_USDC);
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            HYPE_LONG_USD6_AT_BASE - DEBT_USDC,
            NAV_TOLERANCE,
            "market 63 = collateral at the mark minus debt"
        );
    }

    // ------------------------------------------------------------------ LTV cap and floor with the mark price

    /// @notice The Hyperlend LTV cap of the fuses is evaluated with the vault price of WHYPE, i.e. the perp mark: with a
    ///         MaxLtv of 35% the same withdrawal of 100 WHYPE passes at the base mark (LTV after 33.3%) and reverts with
    ///         `HyperlendLtvCapExceeded` once the mark is 10% lower (LTV after 37.0%). The decoded collateral is the
    ///         remaining WHYPE times the mark price, not the RedStone price Hyperlend itself uses.
    function testHyperlendLtvCapIsEvaluatedWithTheWhypeMarkPrice() public {
        _grantSubstratesWithMaxLtv(0.35e18);
        uint256 part = 100e18;

        // base mark: passes
        uint256 snapshotId = vm.snapshotState();
        uint256 suppliedBefore = _supplied(C.WHYPE);
        _execute(_withdrawAction(C.WHYPE, part));
        assertApproxEqAbs(
            _supplied(C.WHYPE) + part,
            suppliedBefore,
            ROUNDING_TOLERANCE,
            "withdrawal passed at the base mark"
        );
        vm.revertToState(snapshotId);

        // mark 10% lower (the Core oracle and the reference move with it): the same withdrawal breaks the cap
        uint256 markRaw = _setMarket((BASE_PRICE_RAW * 90) / 100, 0);
        uint256 remaining = suppliedBefore - part;
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _withdrawAction(C.WHYPE, part);
        vm.prank(ALPHA);
        (bool ok, bytes memory returned) = address(vault).call(abi.encodeCall(vault.execute, (actions)));
        assertFalse(ok, "the withdrawal reverts at the lower mark");

        assertEq(bytes4(returned), HyperlendPositionLib.HyperlendLtvCapExceeded.selector, "selector");
        bytes memory args = new bytes(returned.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = returned[i + 4];
        }
        (uint256 debtUsd, uint256 collateralUsd, uint256 maxLtv) = abi.decode(args, (uint256, uint256, uint256));
        assertEq(maxLtv, 0.35e18, "cap data");
        assertApproxEqAbs(debtUsd, _debt(C.USDC) * 1e12, ROUNDING_TOLERANCE * 1e12, "debt in WAD USD at 1 USD");
        assertApproxEqAbs(
            collateralUsd,
            (remaining * markRaw * 1e14) / 1e18,
            ROUNDING_TOLERANCE * 100,
            "collateral valued with the WHYPE mark price"
        );
        assertGt(debtUsd * 1e18, maxLtv * collateralUsd, "the cap is really exceeded at the mark");
        assertApproxEqAbs(
            (debtUsd * 1e18) / collateralUsd,
            0.37e18,
            0.002e18,
            "LTV after the withdrawal is about 37% at the lower mark"
        );
    }

    /// @notice Floor with debt: when the collateral falls below the debt under the mark price (graph without the Core
    ///         edges, so the market 55 breaker is not involved) market 63 stores 0, never a negative value or a revert;
    ///         just above the debt it stores exactly collateral minus debt
    function testMarketValueFloorsAtZeroWhenCollateralFallsBelowDebt() public {
        _setGraph(false);

        // 25 USD per HYPE: collateral 25,000 > debt 19,620, the market holds the difference
        core.setMarkPx(PERP_INDEX, 250_000);
        _refreshHyperlend();
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            _hypeValueUsd6(HYPE_COUNT, 250_000) - DEBT_USDC,
            NAV_TOLERANCE,
            "collateral minus debt just above the debt"
        );
        assertGt(vault.totalAssetsInMarket(HYPERLEND_MARKET_ID), 5_000e6);

        // 18 USD per HYPE: collateral 18,000 < debt 19,620 -> floored at F = 0
        core.setMarkPx(PERP_INDEX, 180_000);
        assertLt(_hypeValueUsd6(HYPE_COUNT, 180_000), DEBT_USDC, "collateral below debt under the mark");
        assertGt(_debt(C.USDC), 0, "the debt is still there");
        _refreshHyperlend();
        assertEq(vault.totalAssetsInMarket(HYPERLEND_MARKET_ID), 0, "market 63 floored at zero, no revert");
    }

    // ------------------------------------------------------------------ acceptance: flat value

    /// @notice HYPE moves +-5%, +-10%, +-20% and the mark carries a premium up to +-50 bp over the reference. One
    ///         refresh of market 63 refreshes market 55 through the graph; the vault value changes only by rounding
    ///         while the two market values themselves move by the full size x price change.
    function testHedgedVaultValueStaysFlatAcrossPriceMovesAndMarkPremiums() public {
        int256[6] memory movesPct = [int256(-20), -10, -5, 5, 10, 20];
        int256[3] memory premiumsBps = [int256(-50), 0, 50];

        for (uint256 i; i < movesPct.length; ++i) {
            for (uint256 j; j < premiumsBps.length; ++j) {
                uint256 snapshotId = vm.snapshotState();

                uint256 refRaw = (BASE_PRICE_RAW * uint256(int256(100) + movesPct[i])) / 100;
                uint256 markRaw = _setMarket(refRaw, premiumsBps[j]);

                _refreshHyperlend();

                // the two legs moved by the full size x price change (value is not flat because nothing moved)
                assertApproxEqAbs(
                    vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
                    _hypeValueUsd6(HYPE_COUNT, markRaw) - DEBT_USDC,
                    NAV_TOLERANCE,
                    "long leg: collateral at the mark minus the USDC debt"
                );
                assertApproxEqAbs(
                    vault.totalAssetsInMarket(CORE_MARKET_ID),
                    CORE_MARGIN_USD6 + _hypeValueUsd6(HYPE_COUNT, BASE_PRICE_RAW) - _hypeValueUsd6(HYPE_COUNT, markRaw),
                    NAV_TOLERANCE,
                    "short leg priced at the same mark"
                );
                if (movesPct[i] >= 10 || movesPct[i] <= -10) {
                    uint256 longMove = _absDiff(
                        vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
                        HYPE_LONG_USD6_AT_BASE - DEBT_USDC
                    );
                    assertGt(longMove, 5_000e6, "the long leg really moved");
                }

                assertApproxEqAbs(
                    vault.totalAssets(),
                    baseNav,
                    NAV_TOLERANCE,
                    "vault value flat for the move and premium"
                );

                vm.revertToState(snapshotId);
            }
        }
    }

    /// @notice A deposit after a price move refreshes both markets in one transaction at the same price (FullRefresh
    ///         hook): both stored values change, their sum does not, and the new shares are priced at the flat value
    function testDepositAfterPriceMoveRefreshesBothMarketsAtTheSamePrice() public {
        uint256 refRaw = (BASE_PRICE_RAW * 120) / 100;
        uint256 markRaw = _setMarket(refRaw, 50);

        uint256 longBefore = vault.totalAssetsInMarket(HYPERLEND_MARKET_ID);
        uint256 shortBefore = vault.totalAssetsInMarket(CORE_MARKET_ID);
        assertEq(vault.totalAssets(), baseNav, "stored values are stale before the deposit");

        uint256 deposit = 10_000e6;
        uint256 sharesBefore = vault.balanceOf(USER);
        _depositUsdc(deposit);

        uint256 longAfter = vault.totalAssetsInMarket(HYPERLEND_MARKET_ID);
        uint256 shortAfter = vault.totalAssetsInMarket(CORE_MARKET_ID);
        assertGt(longAfter, longBefore + 10_000e6, "market 63 refreshed by the hook");
        assertLt(shortAfter + 10_000e6, shortBefore, "market 55 refreshed by the hook");
        assertApproxEqAbs(
            longAfter,
            _hypeValueUsd6(HYPE_COUNT, markRaw) - DEBT_USDC,
            NAV_TOLERANCE,
            "long: collateral at the mark minus debt"
        );
        assertApproxEqAbs(longAfter + shortAfter, longBefore + shortBefore, NAV_TOLERANCE, "sum of both unchanged");
        assertApproxEqAbs(vault.totalAssets(), baseNav + deposit, NAV_TOLERANCE, "value only grew by the deposit");
        assertApproxEqAbs(
            vault.convertToAssets(vault.balanceOf(USER) - sharesBefore),
            deposit,
            NAV_TOLERANCE,
            "shares minted at the flat price"
        );
    }

    // ------------------------------------------------------------------ execute on one leg, graph, performance fee

    /// @notice An `execute` that touches only Hyperlend refreshes market 55 as well (graph), so the move is not seen as
    ///         a gain and no performance fee is minted
    function testExecuteOnTheLongLegRefreshesBothMarketsAndChargesNoPerformanceFee() public {
        address feeAccount = _enablePerformanceFee();
        _cycleWhype(); // initialises the high-water mark at the base price
        assertEq(vault.balanceOf(feeAccount), 0, "no fee at the base price");

        uint256 markRaw = _setMarket((BASE_PRICE_RAW * 120) / 100, 50);
        uint256 shortBefore = vault.totalAssetsInMarket(CORE_MARKET_ID);

        _cycleWhype();

        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            _hypeValueUsd6(HYPE_COUNT, markRaw) - DEBT_USDC,
            NAV_TOLERANCE,
            "market 63 refreshed"
        );
        assertLt(vault.totalAssetsInMarket(CORE_MARKET_ID) + 10_000e6, shortBefore, "market 55 refreshed by the graph");
        assertApproxEqAbs(vault.totalAssets(), baseNav, NAV_TOLERANCE, "value flat");
        assertEq(vault.balanceOf(feeAccount), 0, "no performance fee on a phantom gain");
    }

    /// @notice Control: without the 55 <-> 63 edges the same `execute` refreshes only the long, the vault value jumps by
    ///         the unhedged long move and a performance fee is minted on that phantom gain
    function testExecuteWithoutTheGraphChargesAPhantomPerformanceFee() public {
        address feeAccount = _enablePerformanceFee();
        _cycleWhype();
        assertEq(vault.balanceOf(feeAccount), 0, "no fee at the base price");

        _setGraph(false);
        _setMarket((BASE_PRICE_RAW * 120) / 100, 0);
        uint256 shortBefore = vault.totalAssetsInMarket(CORE_MARKET_ID);

        _cycleWhype();

        assertEq(vault.totalAssetsInMarket(CORE_MARKET_ID), shortBefore, "market 55 not refreshed without the graph");
        assertGt(vault.totalAssets(), baseNav + 10_000e6, "the long gain is booked alone");
        assertGt(vault.balanceOf(feeAccount), 0, "performance fee minted on the phantom gain");
    }

    // ------------------------------------------------------------------ negative control

    /// @notice The mixed variant: WHYPE is priced at the Core oracle price (the reference) while the short is priced at
    ///         the mark. The vault value then moves by size x (mark - oracle), exactly what the mark feed removes.
    function testOraclePricedLongMovesVaultValueByTheMarkPremium() public {
        HyperCoreHedgeControlPriceFeed controlFeed = new HyperCoreHedgeControlPriceFeed();
        _setPriceSources(address(controlFeed));

        int256[3] memory premiumsBps = [int256(-50), 0, 50];
        for (uint256 j; j < premiumsBps.length; ++j) {
            uint256 snapshotId = vm.snapshotState();

            uint256 refRaw = (BASE_PRICE_RAW * 120) / 100;
            uint256 markRaw = _setMarket(refRaw, premiumsBps[j]);
            controlFeed.setPrice(int256(refRaw * 1e14));

            _refreshHyperlend();

            // the long is worth size x oracle price; the short still loses size x mark
            assertApproxEqAbs(
                vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
                _hypeValueUsd6(HYPE_COUNT, refRaw) - DEBT_USDC,
                NAV_TOLERANCE,
                "long priced at the oracle price"
            );
            int256 expectedDelta = int256(_hypeValueUsd6(HYPE_COUNT, refRaw)) -
                int256(_hypeValueUsd6(HYPE_COUNT, markRaw));
            int256 actualDelta = int256(vault.totalAssets()) - int256(baseNav);
            assertApproxEqAbs(actualDelta, expectedDelta, NAV_TOLERANCE, "value moved by size x (oracle - mark)");
            if (premiumsBps[j] != 0) {
                assertGt(_absDiff(vault.totalAssets(), baseNav), 300e6, "the premium is a real value change");
            } else {
                assertApproxEqAbs(vault.totalAssets(), baseNav, NAV_TOLERANCE, "no premium, no change");
            }

            vm.revertToState(snapshotId);
        }
    }

    // ------------------------------------------------------------------ USDC depeg (C-001)

    /// @notice C-001: the feed prices WHYPE with the calling middleware's USDC price, the same price the perp-equity leg
    ///         uses. With USDC at 0.90 USD every leg (WHYPE via the mark, perp equity, USDC loan, idle USDC) is
    ///         USDC-denominated, so the vault value in USDC units stays flat. Before the fix the WHYPE leg was priced at
    ///         the full mark (USDC taken as 1 USD) while the other legs used 0.90, and NAV would jump by about 11%.
    function testUsdcDepegKeepsWhypeLegAndVaultValueConsistent() public {
        HyperCoreHedgeControlPriceFeed usdcFeed = new HyperCoreHedgeControlPriceFeed();
        usdcFeed.setPrice(0.9e18);

        address[] memory assets = new address[](1);
        assets[0] = C.USDC;
        address[] memory sources = new address[](1);
        sources[0] = address(usdcFeed);
        vm.prank(PRICE_MANAGER);
        priceManager.setAssetsPriceSources(assets, sources);

        _refreshHyperlend();

        (uint256 whypePrice, uint256 whypeDecimals) = priceManager.getAssetPrice(C.WHYPE);
        assertEq(whypeDecimals, 18, "WHYPE price decimals");
        assertApproxEqAbs(whypePrice, (BASE_PRICE_RAW * 1e14 * 9) / 10, 1, "WHYPE price is mark x 0.90");

        assertApproxEqAbs(vault.totalAssets(), baseNav, NAV_TOLERANCE, "value in USDC units flat under a depeg");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            HYPE_LONG_USD6_AT_BASE - DEBT_USDC,
            NAV_TOLERANCE,
            "market 63 in USDC units unchanged"
        );
    }

    // ------------------------------------------------------------------ zero mark

    /// @notice Zero mark with the short open: the refresh of market 63 reverts with the manager error, never a zero price
    function testZeroMarkRefreshRevertsWithUnexpectedPriceResult() public {
        uint256 storedLong = vault.totalAssetsInMarket(HYPERLEND_MARKET_ID);
        uint256 storedShort = vault.totalAssetsInMarket(CORE_MARKET_ID);
        core.setMarkPx(PERP_INDEX, 0);

        vm.expectRevert(PriceOracleMiddlewareManager.UnexpectedPriceResult.selector);
        _refreshHyperlend();

        assertEq(vault.totalAssetsInMarket(HYPERLEND_MARKET_ID), storedLong, "stored market 63 unchanged");
        assertEq(vault.totalAssetsInMarket(CORE_MARKET_ID), storedShort, "stored market 55 unchanged");
        assertEq(vault.totalAssets(), baseNav, "no zero valuation booked");
    }

    /// @notice Zero mark with the short open: a deposit reverts earlier, with the existing mark vs Core oracle band, so
    ///         the new reference gate is not reached (precedence of the existing band)
    function testZeroMarkDepositRevertsWithTheExistingMarkOracleBand() public {
        uint256 storedLong = vault.totalAssetsInMarket(HYPERLEND_MARKET_ID);
        core.setMarkPx(PERP_INDEX, 0);

        deal(C.USDC, USER, 1_000e6);
        vm.startPrank(USER);
        _approveUsdc(1_000e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreValuationLib.HyperCoreMarkOracleDeviation.selector,
                PERP_INDEX,
                uint64(0),
                uint64(BASE_PRICE_RAW)
            )
        );
        vault.deposit(1_000e6, USER);
        vm.stopPrank();

        assertEq(vault.totalAssetsInMarket(HYPERLEND_MARKET_ID), storedLong, "stored market 63 unchanged");
    }

    // ------------------------------------------------------------------ the reference gate is live on the fork

    /// @notice The hook from the factory is wired: a reference price 5% away from the mark stops a deposit with the new
    ///         gate error (the Core oracle stays with the mark, so the existing band passes)
    function testDepositRevertsWhenTheReferenceIsOutsideTheBand() public {
        _mockReference((BASE_PRICE_RAW * 95) / 100);

        deal(C.USDC, USER, 1_000e6);
        vm.startPrank(USER);
        _approveUsdc(1_000e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                BASE_PRICE_RAW * 1e14,
                ((BASE_PRICE_RAW * 95) / 100) * 1e14,
                HOOK_MAX_DEVIATION_BPS
            )
        );
        vault.deposit(1_000e6, USER);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ helpers

    function _absDiff(uint256 a_, uint256 b_) internal pure returns (uint256) {
        return a_ > b_ ? a_ - b_ : b_ - a_;
    }

    function _approveUsdc(uint256 amount_) internal {
        IERC20(C.USDC).approve(address(vault), amount_);
    }

    /// @dev Sets a 10% performance fee through the fee manager of the vault; returns the fee account
    function _enablePerformanceFee() internal returns (address feeAccount_) {
        feeAccount_ = PlasmaVaultGovernance(address(vault)).getPerformanceFeeData().feeAccount;
        address feeManager = FeeAccount(feeAccount_).FEE_MANAGER();
        vm.prank(feeManager);
        PlasmaVaultGovernance(address(vault)).configurePerformanceFee(feeAccount_, 1_000);
    }

    /// @dev `execute` that only touches Hyperlend and leaves the position as it was: withdraw 10% of the WHYPE and
    ///      supply it back
    function _cycleWhype() internal {
        uint256 part = HYPE_WEI / 10;
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _withdrawAction(C.WHYPE, part);
        actions[1] = _supplyAction(C.WHYPE, part);
        _execute(actions);
    }
}
