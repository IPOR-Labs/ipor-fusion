// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {IHyperlendPool} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPool.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @dev Aave-style price oracle of Hyperlend (8-decimal USD prices)
interface IHyperlendOracleLike {
    function getAssetPrice(address asset) external view returns (uint256);
}

/// @title HyperlendBalanceFuseForkTest
/// @notice IL-9776 T15. Fork suite of `HyperlendBalanceFuse` (market 63): the value is F + max(0, C - D) where C is
///         the supply with the collateral flag, F the supply without it and D the debt. Proven against arithmetic
///         built here from aToken and debt token balances and the vault prices, and against `getUserAccountData` of
///         the pool; the floor on an underwater position; the grant rules (K7) and the zero price revert.
/// @dev Tolerances. Against the test's own arithmetic from token balances: `EXACT_TOLERANCE` (2 USDC units, 2e-6 USD)
///      covers the fuse rounding (supply down, debt up, per asset, at most 1e-18 USD each) and the single
///      floor of the USD to USDC conversion. Against `getUserAccountData`: `POOL_TOLERANCE` (3 USDC units, 3e-6 USD):
///      the pool truncates the USD value of every asset to 8 decimals (at most 1e-8 USD per term, four terms with F),
///      which is below one USDC unit, plus the conversion floor and the 1 wei aToken rounding. Both views read the
///      same RedStone feeds (the vault through `latestRoundData`, Hyperlend through `latestAnswer`), so unmocked
///      prices are identical; when prices are moved, both views are moved by `_mockBothPrices`. No `vm.warp`, so the
///      accrual time is the same in the fuse and in the pool reads.
contract HyperlendBalanceFuseForkTest is HyperlendForkTestBase {
    uint256 internal constant WHYPE_AMOUNT = 100e18;
    uint256 internal constant USDC_COLLATERAL = 10_000e6;
    uint256 internal constant FREE_USDC = 500e6;
    uint256 internal constant DONATED_WHYPE = 1e15;
    uint256 internal constant EXACT_TOLERANCE = 2;
    uint256 internal constant POOL_TOLERANCE = 3;

    function _forkBlock() internal pure override returns (uint256) {
        return 6;
    }

    // ------------------------------------------------------------------ K4: independent arithmetic

    /// @notice K4: WHYPE collateral against a USDC debt, value = C - D from the token balances
    function test_K4_value_whypeCollateralUsdcDebt_matchesTokenBalances() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));

        uint256 value = _marketValue();

        uint256 collateralUsd = _usdValue(C.WHYPE, _supplied(C.WHYPE));
        uint256 debtUsd = _usdValue(C.USDC, _debt(C.USDC));
        assertGt(collateralUsd, debtUsd, "position is healthy in the vault view");
        assertGt(value, 0, "value positive");
        assertApproxEqAbs(value, _usdToUnderlying(collateralUsd - debtUsd), EXACT_TOLERANCE, "C - D from balances");
        assertApproxEqAbs(value, _expectedValue(), EXACT_TOLERANCE, "value vs F + max(0, C - D) helper");
        assertApproxEqAbs(value, _expectedNetUnderlying(), EXACT_TOLERANCE, "value vs base net helper");
        assertLt(value, _usdToUnderlying(collateralUsd), "debt is subtracted");
    }

    /// @notice K4: USDC collateral against a WHYPE debt (the other direction)
    function test_K4_value_usdcCollateralWhypeDebt_matchesTokenBalances() public {
        _openUsdcCollateralWhypeDebt(USDC_COLLATERAL, _whypeDebtForUsdcLtv(0.3e18));

        uint256 value = _marketValue();

        uint256 collateralUsd = _usdValue(C.USDC, _supplied(C.USDC));
        uint256 debtUsd = _usdValue(C.WHYPE, _debt(C.WHYPE));
        assertGt(collateralUsd, debtUsd, "position is healthy in the vault view");
        assertApproxEqAbs(value, _usdToUnderlying(collateralUsd - debtUsd), EXACT_TOLERANCE, "C - D from balances");
        assertApproxEqAbs(value, _expectedValue(), EXACT_TOLERANCE, "value vs helper");
    }

    /// @notice K4: free supply (flag off) is added in full on top of C - D
    function test_K4_value_freeSupplyIsAddedToNetCollateral() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        uint256 withoutFree = _marketValue();

        _addFreeUsdcSupply(FREE_USDC);
        assertFalse(_collateralFlag(C.USDC), "USDC supply is not collateral");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE supply is collateral");

        uint256 value = _marketValue();
        uint256 freeUsd = _usdValue(C.USDC, _supplied(C.USDC));
        uint256 collateralUsd = _usdValue(C.WHYPE, _supplied(C.WHYPE));
        uint256 debtUsd = _usdValue(C.USDC, _debt(C.USDC));

        assertApproxEqAbs(
            value,
            _usdToUnderlying(freeUsd + collateralUsd - debtUsd),
            EXACT_TOLERANCE,
            "F + C - D from balances"
        );
        assertApproxEqAbs(value, withoutFree + FREE_USDC, EXACT_TOLERANCE + 1, "free supply adds its own amount");
    }

    // ------------------------------------------------------------------ K4: getUserAccountData

    /// @notice K4: C - D of the pool account data equals the fuse value (no free supply), unmocked fork prices
    function test_K4_value_matchesAccountData_whypeCollateral() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _assertMatchesAccountData(_marketValue());
    }

    /// @notice K4: the same for USDC collateral and a WHYPE debt
    function test_K4_value_matchesAccountData_usdcCollateral() public {
        _openUsdcCollateralWhypeDebt(USDC_COLLATERAL, _whypeDebtForUsdcLtv(0.3e18));
        _assertMatchesAccountData(_marketValue());
    }

    /// @notice K4: with free supply, F is valued with the Hyperlend oracle price and added to C - D of the pool
    function test_K4_value_matchesAccountData_withFreeSupply() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        _assertMatchesAccountData(_marketValue());
    }

    /// @notice K4: both price views moved to the same lower WHYPE price, the two valuations still agree
    function test_K4_value_matchesAccountData_afterPriceMoveInBothViews() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        uint256 valueBefore = _marketValue();

        _mockBothPrices(C.WHYPE, _price8(C.WHYPE) / 2);
        uint256 value = _marketValue();

        assertLt(value, valueBefore, "lower WHYPE price lowers the value");
        _assertMatchesAccountData(value);
    }

    // ------------------------------------------------------------------ floor

    /// @notice Floor: C - D < 0 in the vault view, the refresh does not revert and the value is F
    function test_Floor_underwaterWithFreeSupply_valueIsFreeSupply() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        uint256 healthy = _marketValue();

        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 5);
        assertLt(
            _usdValue(C.WHYPE, _supplied(C.WHYPE)),
            _usdValue(C.USDC, _debt(C.USDC)),
            "underwater in the vault view"
        );

        uint256 value = _marketValue();

        assertLt(value, healthy, "value dropped");
        assertApproxEqAbs(value, _usdToUnderlying(_usdValue(C.USDC, _supplied(C.USDC))), EXACT_TOLERANCE, "value = F");
        assertApproxEqAbs(value, FREE_USDC, EXACT_TOLERANCE + 1, "F is the dealt USDC buffer");
    }

    /// @notice Floor: underwater with no free supply, the value is 0 and nothing reverts
    function test_Floor_underwaterWithoutFreeSupply_valueIsZero() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        assertGt(_marketValue(), 0, "healthy value positive");

        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 5);

        assertEq(_marketValue(), 0, "floored at zero");
        assertEq(vault.totalAssetsInMarket(HYPERLEND_MARKET_ID), 0, "cache holds zero, not a revert");
    }

    /// @notice Floor: healthy position gives F + C - D, the same position underwater gives F, recovering restores it
    function test_Floor_recoversWhenPriceRecovers() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        uint256 healthy = _marketValue();

        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 5);
        uint256 underwater = _marketValue();
        vm.clearMockedCalls();
        uint256 recovered = _marketValue();

        assertLt(underwater, healthy, "underwater below healthy");
        assertEq(recovered, healthy, "value is a pure function of the state, recovers fully");
    }

    /// @notice Floor: the isolated position is floored on its own, an underwater USDC-collateral account
    ///         (WHYPE debt) is floored too when WHYPE gets expensive in the vault view
    function test_Floor_underwaterUsdcCollateralWhypeDebt_valueIsZero() public {
        _openUsdcCollateralWhypeDebt(USDC_COLLATERAL, _whypeDebtForUsdcLtv(0.3e18));
        assertGt(_marketValue(), 0, "healthy value positive");

        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) * 5);

        assertEq(_marketValue(), 0, "floored at zero");
    }

    /// @notice Floor: a user can deposit and withdraw while the position is underwater in the vault view
    function test_Floor_depositAndWithdrawWorkWhileUnderwater() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 5);
        _refreshMarkets();

        uint256 deposit = 10_000e6;
        _depositUsdc(deposit);
        assertGt(vault.balanceOf(USER), 0, "shares minted while underwater");

        uint256 userUsdcBefore = _usdcOf(USER);
        uint256 withdrawAmount = 1_000e6;
        vm.prank(USER);
        vault.withdraw(withdrawAmount, USER, USER);

        assertEq(_usdcOf(USER) - userUsdcBefore, withdrawAmount, "user received the withdrawn USDC");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            FREE_USDC,
            EXACT_TOLERANCE + 1,
            "market still valued at F"
        );
    }

    // ------------------------------------------------------------------ K7: substrates

    /// @notice K7: collateral asset without a grant is skipped, so with the debt asset granted the value is floored at 0
    function test_K7_ungrantedCollateralAsset_isSkipped() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        assertGt(_marketValue(), 0, "granted: value positive");

        _grantOnly(C.USDC);

        assertGt(_supplied(C.WHYPE), 0, "the WHYPE position is still open on the pool");
        assertEq(_marketValue(), 0, "WHYPE supply invisible, USDC debt only, floored");
    }

    /// @notice K7: debt asset without a grant is skipped, the value is the collateral alone
    function test_K7_ungrantedDebtAsset_isSkipped() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        uint256 net = _marketValue();

        _grantOnly(C.WHYPE);
        uint256 value = _marketValue();

        assertGt(_debt(C.USDC), 0, "the USDC debt is still open on the pool");
        assertApproxEqAbs(
            value,
            _usdToUnderlying(_usdValue(C.WHYPE, _supplied(C.WHYPE))),
            EXACT_TOLERANCE,
            "collateral only"
        );
        assertGt(value, net, "invisible debt is not subtracted");
    }

    /// @notice K7: free supply of an asset without a grant is skipped
    function test_K7_ungrantedFreeSupply_isSkipped() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        uint256 withFree = _marketValue();

        _grantOnly(C.WHYPE);
        uint256 value = _marketValue();

        assertGt(_supplied(C.USDC), 0, "the USDC supply is still open on the pool");
        assertApproxEqAbs(
            value,
            _usdToUnderlying(_usdValue(C.WHYPE, _supplied(C.WHYPE))),
            EXACT_TOLERANCE,
            "WHYPE collateral only, no F and no D"
        );
        assertNotEq(value, withFree, "F and D are not counted");
    }

    /// @notice K7: a MaxLtv word and the zero word in the list do not change the value
    function test_K7_maxLtvAndZeroWords_areSkipped() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        uint256 baseline = _marketValue();

        _grantSubstratesWithMaxLtv(0.5e18);
        assertEq(_marketValue(), baseline, "MaxLtv word changes nothing");

        bytes32[] memory s = new bytes32[](4);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        s[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        s[2] = bytes32(0);
        s[3] = HyperlendSubstrateLib.encodeMaxLtv(0.9e18);
        _grantSubstrates(s);
        assertEq(_marketValue(), baseline, "zero word and MaxLtv word change nothing");
    }

    /// @notice K7: an unknown-tag word and a tag-0 word with dirty reserved bits carrying the WHYPE address are not
    ///         assets, so the WHYPE collateral is invisible
    function test_K7_unknownTagAndDirtyWords_areNotAssets() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        assertGt(_marketValue(), 0, "granted: value positive");

        bytes32 unknownTag = bytes32((uint256(0x7f) << 248) | uint256(uint160(C.WHYPE)));
        bytes32[] memory s = new bytes32[](2);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        s[1] = unknownTag;
        _grantSubstrates(s);
        assertEq(_marketValue(), 0, "unknown tag is not an asset");

        bytes32 dirty = bytes32((uint256(1) << 200) | uint256(uint160(C.WHYPE)));
        s[1] = dirty;
        _grantSubstrates(s);
        assertEq(_marketValue(), 0, "dirty reserved bits are not an asset");
    }

    /// @notice K7: a list without any Asset word values the market at 0 although the position exists
    function test_K7_noAssetSubstrate_valueIsZero() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _addFreeUsdcSupply(FREE_USDC);
        assertGt(_marketValue(), 0, "granted: value positive");

        bytes32[] memory s = new bytes32[](1);
        s[0] = HyperlendSubstrateLib.encodeMaxLtv(0.5e18);
        _grantSubstrates(s);

        assertEq(_marketValue(), 0, "no Asset substrate, nothing valued");
    }

    // ------------------------------------------------------------------ price zero

    /// @notice A zero feed price of an asset with a position makes the refresh revert (middleware rejects price 0)
    function test_ZeroPrice_assetWithPosition_refreshReverts() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        _mockVaultPrice(C.WHYPE, 0);

        uint256[] memory ids = new uint256[](1);
        ids[0] = HYPERLEND_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vm.expectRevert(IPriceOracleMiddleware.UnexpectedPriceResult.selector);
        vault.updateMarketsBalances(ids);
    }

    /// @notice The fuse's own guard: a middleware answering price 0 for an asset with a position reverts with the
    ///         fuse error (the real middleware rejects 0 earlier, so the answer is mocked at the middleware)
    function test_ZeroPrice_middlewareAnswersZero_fuseReverts() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _usdcDebtForWhypeLtv(0.3e18));
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, C.WHYPE),
            abi.encode(uint256(0), uint256(18))
        );

        uint256[] memory ids = new uint256[](1);
        ids[0] = HYPERLEND_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        vault.updateMarketsBalances(ids);
    }

    /// @notice A zero price of an asset without a position (WHYPE untouched) is not read by the fuse
    function test_ZeroPrice_assetWithoutPosition_isNotRead() public {
        _openUsdcCollateral(USDC_COLLATERAL);
        uint256 baseline = _marketValue();
        assertEq(_supplied(C.WHYPE), 0, "no WHYPE position");

        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, C.WHYPE),
            abi.encode(uint256(0), uint256(18))
        );

        assertEq(_marketValue(), baseline, "WHYPE price is not read without a WHYPE position");
        assertApproxEqAbs(baseline, USDC_COLLATERAL, EXACT_TOLERANCE + 1, "value is the USDC collateral");
    }

    /// @notice IL-9818: a third party supplies on behalf of the vault in a granted reserve the vault does not use and
    ///         whose vault price is unavailable. The refresh worked while the position was empty (price not read),
    ///         reverts once the donated aToken balance is nonzero, and works again after the price is restored,
    ///         without any change of grants. The Hyperlend pool and its oracle are not mocked.
    function test_ThirdPartySupply_ActivatesUnavailablePrice_AndRecovers() public {
        // The vault holds a normal USDC position; WHYPE is granted (default substrates) but empty
        _openUsdcCollateral(USDC_COLLATERAL);
        assertEq(_supplied(C.WHYPE), 0, "no WHYPE position");
        uint256 baseline = _marketValue();
        assertApproxEqAbs(baseline, USDC_COLLATERAL, EXACT_TOLERANCE + 1, "value is the USDC collateral");

        // The middleware has no usable WHYPE price
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, C.WHYPE),
            abi.encode(uint256(0), uint256(18))
        );
        assertEq(_marketValue(), baseline, "empty WHYPE reserve: the missing price is not read");

        // An unprivileged address supplies on behalf of the vault through the real pool
        address donor = address(0xD0D0);
        deal(C.WHYPE, donor, DONATED_WHYPE);
        vm.startPrank(donor);
        IERC20(C.WHYPE).approve(C.POOL, DONATED_WHYPE);
        IHyperlendPool(C.POOL).supply(C.WHYPE, DONATED_WHYPE, address(vault), 0);
        vm.stopPrank();
        uint256 donated = _supplied(C.WHYPE);
        assertGt(donated, 0, "donated supply is a nonzero aToken balance");
        assertTrue(donor != address(vault) && donor != ALPHA, "donor is unprivileged");

        // Valuation is fail-closed: the guard of `_convertToUsd` fires
        uint256[] memory ids = new uint256[](1);
        ids[0] = HYPERLEND_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedQuoteCurrencyFromOracle.selector));
        vault.updateMarketsBalances(ids);

        // Recovery: the price works again, grants untouched
        vm.clearMockedCalls();
        uint256 value = _marketValue();
        uint256 donatedUnderlying = _usdToUnderlying(_usdValue(C.WHYPE, donated));
        assertGt(donatedUnderlying, 0, "donated supply has value");
        assertApproxEqAbs(value, baseline + donatedUnderlying, EXACT_TOLERANCE + 1, "value includes the donation");
    }

    /// @notice IL-9818: the smallest third-party supply that activates the price read. 1 wei is rejected by the pool
    ///         (`InvalidAmount`, the scaled amount rounds to zero), 2 wei yields a nonzero aToken balance and already
    ///         makes the refresh revert when the WHYPE price is unavailable
    function test_ThirdPartySupply_dustThreshold_isTwoWei() public {
        _openUsdcCollateral(USDC_COLLATERAL);
        vm.mockCall(
            address(oracle),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, C.WHYPE),
            abi.encode(uint256(0), uint256(18))
        );

        address donor = address(0xD0D0);
        deal(C.WHYPE, donor, 2);
        vm.startPrank(donor);
        IERC20(C.WHYPE).approve(C.POOL, 2);
        vm.expectRevert();
        IHyperlendPool(C.POOL).supply(C.WHYPE, 1, address(vault), 0);
        assertEq(_supplied(C.WHYPE), 0, "1 wei creates no balance");
        IHyperlendPool(C.POOL).supply(C.WHYPE, 2, address(vault), 0);
        vm.stopPrank();
        assertGt(_supplied(C.WHYPE), 0, "2 wei creates a nonzero aToken balance");

        uint256[] memory ids = new uint256[](1);
        ids[0] = HYPERLEND_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedQuoteCurrencyFromOracle.selector));
        vault.updateMarketsBalances(ids);
    }

    // ------------------------------------------------------------------ helpers

    /// @dev USDC borrowed so that D = `ltv_` of the USD value of `WHYPE_AMOUNT`
    function _usdcDebtForWhypeLtv(uint256 ltv_) internal view returns (uint256) {
        return _usdToUnderlying((_usdValue(C.WHYPE, WHYPE_AMOUNT) * ltv_) / WAD);
    }

    /// @dev WHYPE borrowed so that D = `ltv_` of the USD value of `USDC_COLLATERAL`
    function _whypeDebtForUsdcLtv(uint256 ltv_) internal view returns (uint256) {
        return _amountForUsd(C.WHYPE, (_usdValue(C.USDC, USDC_COLLATERAL) * ltv_) / WAD);
    }

    /// @dev Supplies `amount_` USDC (dealt) and turns its collateral flag off in the same `execute`, so the supply
    ///      is free supply F
    function _addFreeUsdcSupply(uint256 amount_) internal {
        _dealToVault(C.USDC, amount_);
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _supplyAction(C.USDC, amount_);
        actions[1] = _disableCollateralAction(C.USDC);
        _execute(actions);
    }

    function _grantOnly(address asset_) internal {
        bytes32[] memory s = new bytes32[](1);
        s[0] = HyperlendSubstrateLib.encodeAsset(asset_);
        _grantSubstrates(s);
    }

    function _usdcOf(address account_) internal view returns (uint256) {
        return IERC20Balance(C.USDC).balanceOf(account_);
    }

    /// @dev Test arithmetic of the fuse formula from token balances and flags: F + max(0, C - D), in USDC units
    function _expectedValue() internal view returns (uint256) {
        uint256 collateralUsd;
        uint256 freeUsd;
        uint256 debtUsd;
        address[2] memory assets = [C.WHYPE, C.USDC];
        for (uint256 i; i < 2; ++i) {
            uint256 supplyUsd = _usdValue(assets[i], _supplied(assets[i]));
            if (_collateralFlag(assets[i])) {
                collateralUsd += supplyUsd;
            } else {
                freeUsd += supplyUsd;
            }
            debtUsd += _usdValue(assets[i], _debt(assets[i]));
        }
        return _usdToUnderlying(collateralUsd > debtUsd ? freeUsd + (collateralUsd - debtUsd) : freeUsd);
    }

    /// @dev Compares `value_` (USDC units) with `getUserAccountData` (C - D, 8 decimals, Hyperlend prices) plus F
    ///      valued with the Hyperlend oracle prices
    function _assertMatchesAccountData(uint256 value_) internal view {
        (uint256 collateralBase, uint256 debtBase, , , , ) = IHyperlendPool(C.POOL).getUserAccountData(address(vault));
        assertGt(collateralBase, debtBase, "healthy in the pool view");

        uint256 freeBase;
        address[2] memory assets = [C.WHYPE, C.USDC];
        for (uint256 i; i < 2; ++i) {
            if (!_collateralFlag(assets[i])) {
                freeBase +=
                    (_supplied(assets[i]) * IHyperlendOracleLike(C.HYPERLEND_ORACLE).getAssetPrice(assets[i])) /
                    10 ** _decimalsOf(assets[i]);
            }
        }

        uint256 poolValueUsdc = _usdToUnderlying((freeBase + collateralBase - debtBase) * 1e10);
        assertGt(poolValueUsdc, 0, "pool-side value positive");
        assertApproxEqAbs(value_, poolValueUsdc, POOL_TOLERANCE, "fuse value vs getUserAccountData + F");
    }
}

interface IERC20Balance {
    function balanceOf(address account_) external view returns (uint256);
}
