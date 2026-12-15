// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingBalanceFuseForkTest
/// @notice Fork suite of `ListaLendingBalanceFuse` on the real Moolah (IL-9834 T15, K5, DA-11): agreement with the
///         independent NAV calculator after deposit, debt and collateral, no price for an empty position, a missing
///         price with a position reverts with `UnsupportedAsset`, a zero price with `UnexpectedPriceResult`, and
///         non-market words are skipped. Fork block offset 7, no `vm.warp`.
contract ListaLendingBalanceFuseForkTest is ListaLendingForkTestBase {
    uint256 internal constant PRICED_MARKET = LISTA_LENDING_MARKET_ID;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 7;
    }

    /// @dev K5: the vault value of market 65 equals the calculator after a deposit, after collateral and after a
    ///      borrow; a borrow moves value from the market to idle USD1, so the NAV does not change.
    function testShouldAgreeWithCalculatorForDepositDebtAndCollateral() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 supplyAmount = 10_000e18;

        // deposit
        Position memory beforeSupply = _position(market);
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, market, supplyAmount);
        _act(_actSupply(market, supplyAmount));
        assertGt(_position(market).supplyShares, beforeSupply.supplyShares, "supply shares must grow");
        uint256 valueAfterSupply = _market65Value();
        assertApproxEqRel(valueAfterSupply, _calculatedMarket65Value(), NAV_TOLERANCE_REL, "deposit vs calculator");
        assertApproxEqAbs(valueAfterSupply, supplyAmount, 100, "the deposit is valued at its USD1 amount");
        _assertNav("after deposit");

        // collateral: worth about 100_000 USD, valued with the collateral price
        uint256 collateral = _tokensWorth(A.BTCB, 100_000e18);
        _fund(A.BTCB, address(vault), collateral);
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            A.BTCB,
            market,
            collateral
        );
        _act(_actDepositCollateral(market, collateral));
        assertEq(_position(market).collateral, collateral, "collateral in Moolah");
        uint256 valueAfterCollateral = _market65Value();
        assertApproxEqRel(
            valueAfterCollateral,
            _calculatedMarket65Value(),
            NAV_TOLERANCE_REL,
            "collateral vs calculator"
        );
        assertApproxEqRel(
            valueAfterCollateral - valueAfterSupply,
            _usd1Worth(100_000e18),
            NAV_TOLERANCE_REL,
            "the collateral adds its USD value"
        );
        _assertNav("after collateral");

        // debt: the borrowed USD1 leaves the market value and lands in idle USD1, the NAV is unchanged
        uint256 navBeforeBorrow = _navVault();
        uint256 borrowAmount = 40_000e18;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), market, 0, 0);
        _act(_actBorrow(market, borrowAmount));
        assertGt(_position(market).borrowShares, 0, "borrow shares");
        uint256 valueAfterBorrow = _market65Value();
        assertApproxEqRel(valueAfterBorrow, _calculatedMarket65Value(), NAV_TOLERANCE_REL, "debt vs calculator");
        assertApproxEqAbs(
            valueAfterCollateral - valueAfterBorrow,
            borrowAmount,
            borrowAmount / 1e6,
            "the debt lowers the market value by the borrowed amount"
        );
        assertApproxEqRel(_navVault(), navBeforeBorrow, NAV_TOLERANCE_REL, "borrowing does not change the NAV");
        _assertNav("after borrow");
    }

    /// @dev DA-11 and the revert case: a position with a granted collateral word needs the collateral price, an empty
    ///      position needs none. The twins: the priced valuation passes, the restored price passes again.
    function testShouldRevertWithUnsupportedAssetWhenCollateralPriceMissingForPosition() external {
        bytes32 market = A.ID_BTCB_USD1;
        _openCollateralPosition(market, A.BTCB, 100_000e18);

        // twin: with a price the valuation passes and counts the collateral
        _refreshMarkets();
        uint256 priced = _market65Value();
        assertApproxEqRel(priced, _usd1Worth(100_000e18), 1e15, "collateral is valued");

        // refusal: no price source for the collateral token while the vault holds the collateral
        _removePriceSource(A.BTCB);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnsupportedAsset.selector));
        _refreshMarkets();
        // the cached value is untouched by the refused refresh
        assertEq(_market65Value(), priced, "cache must not change after the refused refresh");

        // the price comes back, the valuation passes again
        _setPrice8(A.BTCB, _listaPrice(A.BTCB));
        _refreshMarkets();
        assertApproxEqRel(_market65Value(), _usd1Worth(100_000e18), 1e15, "valuation passes with the price back");
    }

    /// @dev C-012: a zero price of the collateral token, from the real middleware, ends in `UnexpectedPriceResult`.
    ///      BTCB is chosen because the vault holds no BTCB once the whole collateral is in Moolah, so the only read of
    ///      its price is the fuse's own.
    function testShouldRevertWithUnexpectedPriceResultWhenCollateralPriceIsZeroForPosition() external {
        bytes32 market = A.ID_BTCB_USD1;
        _openCollateralPosition(market, A.BTCB, 100_000e18);

        // twin: with a price the valuation passes and counts the collateral
        _refreshMarkets();
        uint256 priced = _market65Value();
        assertApproxEqRel(priced, _usd1Worth(100_000e18), 1e15, "collateral is valued");

        // refusal: the price source reports zero while the vault holds the collateral
        _setPrice8(A.BTCB, 0);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnexpectedPriceResult.selector));
        _refreshMarkets();
        // the cached value is untouched by the refused refresh
        assertEq(_market65Value(), priced, "cache must not change after the refused refresh");

        // the price comes back, the valuation passes again
        _setPrice8(A.BTCB, _listaPrice(A.BTCB));
        _refreshMarkets();
        assertApproxEqRel(_market65Value(), _usd1Worth(100_000e18), 1e15, "valuation passes with the price back");
    }

    /// @dev DA-11: a position without anything in it, and markets the vault never touched, need no price. The twin of
    ///      the revert test above: only an existing position asks for the price.
    function testShouldNeedNoPriceForEmptyPosition() external {
        // given: neither collateral token has a price and the vault has no position in any granted market
        _removePriceSource(A.BTCB);
        _removePriceSource(A.XAUT);
        Position memory btcb = _position(A.ID_BTCB_USD1);
        Position memory xaut = _position(A.ID_XAUT_USD1);
        assertEq(btcb.supplyShares + btcb.borrowShares + btcb.collateral, 0, "fixture: empty BTCB position");
        assertEq(xaut.supplyShares + xaut.borrowShares + xaut.collateral, 0, "fixture: empty XAUt position");

        // when
        _refreshMarkets();

        // then
        assertEq(_market65Value(), 0, "empty positions are worth zero");
        assertApproxEqRel(_navVault(), _initialDeposit(), NAV_TOLERANCE_REL, "NAV is the idle USD1");

        // the loan token price is not needed for a market where the vault only holds a supply position either side:
        // supply on the BTCB market needs only the USD1 price, which the vault has
        _act(_actSupply(A.ID_BTCB_USD1, 1_000e18));
        _refreshMarkets();
        assertApproxEqAbs(_market65Value(), 1_000e18, 100, "supply position needs no collateral price");
        _assertNav("supply without a collateral price");
    }

    /// @dev DA-06 and DA-11: collateral and provider words are skipped, only market words are valued.
    function testShouldSkipNonMarketWords() external {
        bytes32 market = A.ID_BTCB_USD1;
        _act(_actSupply(market, 10_000e18));
        _refreshMarkets();

        // only the market word
        bytes32[] memory words = new bytes32[](1);
        words[0] = market;
        _grantMarket65(words);
        _refreshMarkets();
        uint256 withOnlyMarketWord = _market65Value();
        assertApproxEqAbs(withOnlyMarketWord, 10_000e18, 100, "fixture: supply is valued");

        // the market word plus collateral and provider words: the same value
        words = new bytes32[](5);
        words[0] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        words[1] = ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER);
        words[2] = market;
        words[3] = ListaLendingSubstrateLib.encodeCollateral(A.XAUT);
        words[4] = ListaLendingSubstrateLib.encodeProvider(A.BNB_PROVIDER);
        _grantMarket65(words);
        _refreshMarkets();
        assertEq(_market65Value(), withOnlyMarketWord, "non-market words add nothing");
        assertApproxEqRel(_market65Value(), _calculatedMarket65Value(), NAV_TOLERANCE_REL, "calculator agrees");
        _assertNav("with non-market words");

        // without the market word the position (still in Moolah) is not valued: only non-market words are skipped
        words = new bytes32[](3);
        words[0] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        words[1] = ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER);
        words[2] = ListaLendingSubstrateLib.encodeCollateral(A.XAUT);
        _grantMarket65(words);
        _refreshMarkets();
        assertGt(_position(market).supplyShares, 0, "the position is still in Moolah");
        assertEq(_market65Value(), 0, "no market word, no value");
        assertEq(_calculatedMarket65Value(), 0, "calculator agrees: no granted market");
    }

    /// @dev K5 "co do zaokrągleń": the value the vault caches for market 65 equals the calculator's value converted
    ///      with the vault middleware's USD1 price within a few wei (not the 1e-6 relative band of `_assertNav`), for a
    ///      position with supply, collateral and debt on the BTCB market and a supply on the XAUt market.
    function testShouldMatchCalculatorWithinFewWeiForMarket65() external {
        bytes32 market = A.ID_BTCB_USD1;
        _act(_actSupply(market, 12_345_678_901_234_567_891_011));
        _act(_actSupply(A.ID_XAUT_USD1, 7_654_321_098_765_432_109_876));
        _openCollateralPosition(market, A.BTCB, 100_000e18);
        _act(_actBorrow(market, 33_333_333_333_333_333_333));
        _refreshMarkets();

        uint256 cached = _market65Value();
        uint256 expected = _calculatedMarket65Value();
        assertGt(expected, 100_000e18, "fixture: a real position");
        assertApproxEqAbs(cached, expected, 5, "market 65 value must equal the calculator within a few wei");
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

    /// @dev Deposits collateral worth `usd_` (WAD) into `market_` through the collateral fuse.
    function _openCollateralPosition(bytes32 market_, address token_, uint256 usd_) internal {
        uint256 collateral = _tokensWorth(token_, usd_);
        _fund(token_, address(vault), collateral);
        Position memory before = _position(market_);
        _act(_actDepositCollateral(market_, collateral));
        assertEq(_position(market_).collateral, before.collateral + collateral, "collateral in Moolah");
    }

    /// @dev Amount of `token_` worth `usd_` (WAD USD) at the vault middleware price.
    function _tokensWorth(address token_, uint256 usd_) internal view returns (uint256) {
        return (usd_ * 10 ** IERC20Metadata(token_).decimals()) / _priceOf(token_);
    }

    /// @dev USD1 units (18 decimals) worth `usd_` WAD USD at the vault middleware price of USD1.
    function _usd1Worth(uint256 usd_) internal view returns (uint256) {
        return (usd_ * 1e18) / _priceOf(A.USD1);
    }

    /// @dev Value of market 65 as the vault caches it after the fuse ran, in USD1 units.
    function _market65Value() internal view returns (uint256) {
        return vault.totalAssetsInMarket(PRICED_MARKET);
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
}
