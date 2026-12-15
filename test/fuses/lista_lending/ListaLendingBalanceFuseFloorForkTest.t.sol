// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Market, MarketParams, Position, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {IMoolahTest} from "./ListaLendingTestInterfaces.sol";

/// @title ListaLendingBalanceFuseFloorForkTest
/// @notice Fork suite of the per-market floor of `ListaLendingBalanceFuse` on the real Moolah (IL-9834 T15, K8, DA-04):
///         an underwater market next to a healthy one, the only market underwater, a healthy configuration, a revoked
///         collateral word with debt and the mixed-market boundary with a real liquidation. Fork block offset 8, no
///         `vm.warp`.
contract ListaLendingBalanceFuseFloorForkTest is ListaLendingForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 8;
    }

    /// @dev K8 on the fork: BTCB market underwater (collateral 45_000 USD, debt 60_000 USD), XAUt market healthy
    ///      (collateral 100_000 USD, debt 30_000 USD). The vault values only the healthy market.
    function testShouldValueOnlyHealthyMarketWhenOtherMarketIsUnderwater() external {
        // given
        _openPosition(A.ID_XAUT_USD1, A.XAUT, 100_000e18, 30_000e18);
        _openPosition(A.ID_BTCB_USD1, A.BTCB, 100_000e18, 60_000e18);
        assertTrue(_isHealthy(A.ID_BTCB_USD1), "twin: the BTCB market is healthy before the price drop");
        _setPriceBoth(A.BTCB, (_listaPrice(A.BTCB) * 45) / 100);
        assertFalse(_isHealthy(A.ID_BTCB_USD1), "the BTCB market is underwater in Moolah");
        assertTrue(_isHealthy(A.ID_XAUT_USD1), "the XAUt market is healthy in Moolah");

        // when
        _refreshMarkets();

        // then: the underwater market contributes zero and does not lower the healthy one
        int256 healthy = _marketValueUsd(A.ID_XAUT_USD1);
        int256 underwater = _marketValueUsd(A.ID_BTCB_USD1);
        assertGt(healthy, 0, "fixture: the XAUt market has a positive value");
        assertLt(underwater, 0, "fixture: the BTCB market has a negative net value");
        assertApproxEqRel(
            _market65Value(),
            _usd1Worth(uint256(healthy)),
            NAV_TOLERANCE_REL,
            "only the healthy market is valued"
        );
        assertGt(
            _usd1Worth(uint256(healthy)),
            _usd1Worth(uint256(healthy + underwater)),
            "the floor matters in this scenario"
        );
        assertApproxEqRel(_market65Value(), _calculatedMarket65Value(), NAV_TOLERANCE_REL, "calculator agrees");
        _assertNav("underwater next to healthy");
    }

    /// @dev K8 on the fork: the only granted market is underwater, the value is zero and the refresh does not revert.
    function testShouldReturnZeroWhenOnlyMarketIsUnderwater() external {
        // given: only the BTCB market (and its collateral word) is granted
        bytes32[] memory words = new bytes32[](2);
        words[0] = A.ID_BTCB_USD1;
        words[1] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        _grantMarket65(words);
        _openPosition(A.ID_BTCB_USD1, A.BTCB, 100_000e18, 60_000e18);
        _refreshMarkets();
        assertGt(_market65Value(), 0, "twin: the healthy position is valued");

        // when
        _setPriceBoth(A.BTCB, (_listaPrice(A.BTCB) * 45) / 100);
        assertFalse(_isHealthy(A.ID_BTCB_USD1), "the market is underwater in Moolah");
        _refreshMarkets();

        // then
        assertLt(_marketValueUsd(A.ID_BTCB_USD1), 0, "fixture: the net value is negative");
        assertEq(_market65Value(), 0, "an underwater market is worth zero");
        assertApproxEqRel(_navVault(), _calculatedNavIdleOnly(), NAV_TOLERANCE_REL, "NAV is the idle USD1");
        _assertNav("only market underwater");
    }

    /// @dev K8 on the fork: a borrow market and a supply-only market, both healthy, keep the unfloored sum.
    function testShouldKeepValueOfHealthyConfiguration() external {
        // given
        _openPosition(A.ID_BTCB_USD1, A.BTCB, 100_000e18, 40_000e18);
        _act(_actSupply(A.ID_XAUT_USD1, 5_000e18));
        assertTrue(_isHealthy(A.ID_BTCB_USD1), "the borrow market is healthy");

        // when
        _refreshMarkets();

        // then
        int256 borrowMarket = _marketValueUsd(A.ID_BTCB_USD1);
        int256 supplyMarket = _marketValueUsd(A.ID_XAUT_USD1);
        assertGt(borrowMarket, 0, "fixture: the borrow market is positive");
        assertGt(supplyMarket, 0, "fixture: the supply market is positive");
        assertApproxEqRel(
            _market65Value(),
            _usd1Worth(uint256(borrowMarket + supplyMarket)),
            NAV_TOLERANCE_REL,
            "the floor changes nothing"
        );
        assertApproxEqRel(_market65Value(), _calculatedMarket65Value(), NAV_TOLERANCE_REL, "calculator agrees");
        _assertNav("healthy configuration");
    }

    /// @dev A revoked collateral word hides the collateral: with debt the market is worth zero (no revert); granting
    ///      the word again brings the value back.
    function testShouldReturnZeroWhenCollateralWordRevokedWithDebtAndRestoreOnRegrant() external {
        // given: collateral worth 100_000 USD, debt 40_000 USD
        bytes32 market = A.ID_BTCB_USD1;
        _openPosition(market, A.BTCB, 100_000e18, 40_000e18);
        _refreshMarkets();
        uint256 granted = _market65Value();
        assertApproxEqRel(granted, _usd1Worth(60_000e18), 1e15, "twin: with the word the value is collateral - debt");

        // when: the collateral word is revoked (the whole list is replaced without it)
        bytes32[] memory words = new bytes32[](3);
        words[0] = A.ID_BTCB_USD1;
        words[1] = A.ID_XAUT_USD1;
        words[2] = ListaLendingSubstrateLib.encodeCollateral(A.XAUT);
        _grantMarket65(words);
        _refreshMarkets();

        // then
        assertGt(_position(market).collateral, 0, "the collateral is still in Moolah");
        assertLt(_marketValueUsd(market), 0, "hidden collateral: negative net value");
        assertEq(_market65Value(), 0, "a revoked word with debt gives zero, no revert");
        _assertNav("collateral word revoked");

        // when: the word is granted again
        words[2] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        _grantMarket65(words);
        _refreshMarkets();

        // then
        assertApproxEqAbs(_market65Value(), granted, granted / 1e9, "the value comes back after re-granting");
        _assertNav("collateral word granted again");
    }

    /// @dev DA-04 boundary with a real liquidation. The vault supplies more than half of the XAUt -> USD1 market
    ///      supply, borrows in the same market and the collateral price drops so that the position is slightly
    ///      underwater. A whitelisted liquidator seizes the whole collateral: the incentive lowers the repayment, the
    ///      remaining debt is written off against all lenders, the vault included. The value after the liquidation is
    ///      lower than the valuation before it, and matches the calculator.
    function testShouldValueMixedMarketAboveWhatIsLeftAfterRealLiquidation() external {
        bytes32 market = A.ID_XAUT_USD1;
        MarketParams memory params = _params(market);

        // given: the vault holds more than 50% of the market supply
        uint256 existingSupply = _moolah().market(Id.wrap(market)).totalSupplyAssets;
        uint256 supplyAmount = existingSupply + existingSupply / 10;
        _fund(A.USD1, address(vault), supplyAmount);
        _act(_actSupply(market, supplyAmount));
        Market memory marketState = _moolah().market(Id.wrap(market));
        assertGe(
            uint256(_position(market).supplyShares) * 2,
            uint256(marketState.totalSupplyShares),
            "the vault holds at least 50% of the market supply"
        );

        // and: collateral worth 100_000 USD, debt 74_000 USD (LLTV 0.77, healthy)
        _openPosition(market, A.XAUT, 100_000e18, 74_000e18);
        assertTrue(_isHealthy(market), "twin: the position is healthy before the price drop");

        // when: the collateral price drops by 25%, in the vault middleware and in the Lista oracle
        _setPriceBoth(A.XAUT, (_listaPrice(A.XAUT) * 75) / 100);
        assertFalse(_isHealthy(market), "the position is underwater in Moolah");
        _refreshMarkets();
        uint256 valueBefore = _market65Value();
        assertApproxEqRel(valueBefore, _calculatedMarket65Value(), NAV_TOLERANCE_REL, "valuation matches calculator");
        int256 netBefore = _marketValueUsd(market);
        assertGt(netBefore, 0, "fixture: the collateral still covers the debt in USD, the position is slightly under");

        // and: a whitelisted liquidator seizes the whole collateral
        address liquidator = IMoolahTest(A.MOOLAH).getLiquidationWhitelist(Id.wrap(market))[0];
        uint256 collateral = _position(market).collateral;
        uint256 repayment = _assetsOf(market).borrowAssets;
        _fund(A.USD1, liquidator, repayment + repayment / 10);
        vm.startPrank(liquidator);
        IERC20(A.USD1).approve(A.MOOLAH, type(uint256).max);
        _moolah().liquidate(params, address(vault), collateral, 0, "");
        vm.stopPrank();

        // then: the position is closed, the supply is written down by the bad debt
        Position memory after_ = _position(market);
        assertEq(after_.collateral, 0, "the whole collateral was seized");
        assertEq(after_.borrowShares, 0, "the bad debt was written off");
        assertGt(after_.supplyShares, 0, "the vault keeps its supply shares");
        Market memory marketAfter = _moolah().market(Id.wrap(market));
        assertLt(
            uint256(marketAfter.totalSupplyAssets),
            uint256(marketState.totalSupplyAssets),
            "the market supply was written down"
        );

        _refreshMarkets();
        uint256 valueAfter = _market65Value();
        assertApproxEqRel(valueAfter, _calculatedMarket65Value(), NAV_TOLERANCE_REL, "after liquidation vs calculator");
        assertLt(valueAfter, valueBefore, "the plain floor overstates the mixed market against the liquidation");
        emit log_named_uint("DA-04 valuation before liquidation (USD1 wei)", valueBefore);
        emit log_named_uint("DA-04 value after liquidation (USD1 wei)", valueAfter);
        emit log_named_uint(
            "DA-04 vault supply shares of total (bps)",
            (uint256(after_.supplyShares) * 1e4) / marketAfter.totalSupplyShares
        );
        _assertNav("after the liquidation");
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // HELPERS
    // ---

    /// @dev Executes one action and asserts that the vault left no allowance to Moolah.
    function _act(FuseAction memory action_) internal {
        _execute(action_);
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
        _assertAllowanceZero(A.XAUT);
    }

    /// @dev Deposits collateral worth `collateralUsd_` (WAD) and borrows `borrowAssets_` USD1 in `market_`; both
    ///      actions go through our fuses (events) and move the Moolah position.
    function _openPosition(bytes32 market_, address token_, uint256 collateralUsd_, uint256 borrowAssets_) internal {
        uint256 collateral = (collateralUsd_ * 10 ** IERC20Metadata(token_).decimals()) / _priceOf(token_);
        _fund(token_, address(vault), collateral);
        Position memory before = _position(market_);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            token_,
            market_,
            collateral
        );
        _act(_actDepositCollateral(market_, collateral));
        assertEq(_position(market_).collateral, before.collateral + collateral, "collateral in Moolah");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), market_, 0, 0);
        _act(_actBorrow(market_, borrowAssets_));
        assertGt(_position(market_).borrowShares, before.borrowShares, "borrow shares grew");
    }

    function _isHealthy(bytes32 market_) internal view returns (bool) {
        return IMoolahTest(A.MOOLAH).isHealthy(_params(market_), Id.wrap(market_), address(vault));
    }

    /// @dev USD1 units (18 decimals) worth `usd_` WAD USD at the vault middleware price of USD1.
    function _usd1Worth(uint256 usd_) internal view returns (uint256) {
        return (usd_ * 1e18) / _priceOf(A.USD1);
    }

    /// @dev Value of market 65 as the vault caches it after the fuse ran, in USD1 units.
    function _market65Value() internal view returns (uint256) {
        return vault.totalAssetsInMarket(LISTA_LENDING_MARKET_ID);
    }

    /// @dev Independent value of market 65 in USD1 units: each granted market floored at zero, from the calculator.
    function _calculatedMarket65Value() internal view returns (uint256 assets_) {
        bytes32[] memory ids = _grantedMarketIds();
        uint256 usd;
        for (uint256 i; i < ids.length; ++i) {
            int256 value = _marketValueUsd(ids[i]);
            if (value > 0) {
                usd += uint256(value);
            }
        }
        assets_ = (usd * 1e18) / _priceOf(A.USD1);
    }

    /// @dev Idle USD1 of the vault (the NAV when market 65 is worth zero and market 7 is empty).
    function _calculatedNavIdleOnly() internal view returns (uint256) {
        return IERC20(A.USD1).balanceOf(address(vault));
    }
}
