// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IHyperlendPool} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperlendPoolDataProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";
import {IPriceFeed} from "../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @dev Minimal view of the Aave-style Hyperlend oracle, declared locally on purpose
interface IHyperlendOracleProbe {
    function getAssetPrice(address asset_) external view returns (uint256);

    function getSourceOfAsset(address asset_) external view returns (address);
}

/// @dev Minimal view of the legacy Chainlink-style feed function the Hyperlend oracle may read
interface ILegacyFeedProbe {
    function latestAnswer() external view returns (int256);
}

/// @title HyperlendPoolCompatibilityForkTest
/// @notice IL-9776 T03. Proves on a HyperEVM fork, against the REAL Hyperlend pool, the assumptions Z1-Z12 the
///         Hyperlend fuse family relies on. The pool is called directly as a plain user, no vault is involved.
contract HyperlendPoolCompatibilityForkTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;

    IHyperlendPool internal constant POOL = IHyperlendPool(C.POOL);
    IHyperlendPoolDataProvider internal constant DATA = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER);
    IERC20 internal constant WHYPE = IERC20(C.WHYPE);
    IERC20 internal constant USDC = IERC20(C.USDC);

    /// @dev Pool error returned when enabling a zero-balance reserve as collateral (selector 0x5fe10377)
    error UnderlyingBalanceZero();

    uint256 internal constant VARIABLE = 2;

    address internal user;

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), C.BASE_FORK_BLOCK);
        user = makeAddr("user");
    }

    // ------------------------------------------------------------------ helpers

    function _fund(address asset_, uint256 amount_) internal {
        deal(asset_, user, amount_);
        vm.startPrank(user);
        IERC20(asset_).approve(C.POOL, type(uint256).max);
        vm.stopPrank();
    }

    function _supply(address asset_, uint256 amount_) internal {
        vm.prank(user);
        POOL.supply(asset_, amount_, user, 0);
    }

    function _borrow(address asset_, uint256 amount_) internal {
        vm.prank(user);
        POOL.borrow(asset_, amount_, VARIABLE, 0, user);
    }

    function _tokens(address asset_) internal view returns (address aToken_, address debtToken_) {
        address stable;
        (aToken_, stable, debtToken_) = DATA.getReserveTokensAddresses(asset_);
        assertEq(stable, address(0), "stable debt token must be zero");
    }

    function _flag(address asset_) internal view returns (bool flag_) {
        (, , , , , , , , flag_) = DATA.getUserReserveData(asset_, user);
    }

    function _hf() internal view returns (uint256 hf_) {
        (, , , , , hf_) = POOL.getUserAccountData(user);
    }

    function _virtual(address asset_) internal view returns (uint256) {
        return POOL.getVirtualUnderlyingBalance(asset_);
    }

    function _mockFeedPrice(address feed_, int256 price_) internal {
        vm.mockCall(feed_, abi.encodeWithSelector(ILegacyFeedProbe.latestAnswer.selector), abi.encode(price_));
        vm.mockCall(
            feed_,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), price_, block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _revertData(bytes memory callData_) internal returns (bool ok_, bytes memory ret_) {
        vm.prank(user);
        (ok_, ret_) = C.POOL.call(callData_);
    }

    // ------------------------------------------------------------------ provider wiring

    function test_Provider_WiringMatchesConstants() public view {
        IHyperlendPoolAddressesProvider p = IHyperlendPoolAddressesProvider(C.POOL_ADDRESSES_PROVIDER);
        assertEq(p.getPool(), C.POOL, "pool");
        assertEq(p.getPoolDataProvider(), C.POOL_DATA_PROVIDER, "data provider");
        assertEq(IHyperlendOracleProbe(C.HYPERLEND_ORACLE).getSourceOfAsset(C.WHYPE), C.REDSTONE_HYPE_FEED, "HYPE src");
        assertEq(IHyperlendOracleProbe(C.HYPERLEND_ORACLE).getSourceOfAsset(C.USDC), C.REDSTONE_USDC_FEED, "USDC src");
    }

    // ------------------------------------------------------------------ Z1

    /// @notice Z1: getUserReserveData has the 9-field shape and agrees with token balances and the collateral state
    function test_Z1_getUserReserveData_shapeAndBalances() public {
        _fund(C.USDC, 20_000e6);
        _fund(C.WHYPE, 100e18);
        _supply(C.USDC, 20_000e6);
        _supply(C.WHYPE, 100e18);
        _borrow(C.WHYPE, 10e18);

        _checkUsdcReserveData();
        _checkWhypeReserveData();
    }

    function _checkUsdcReserveData() internal view {
        (address aUsdc, ) = _tokens(C.USDC);
        (uint256 aBal, uint256 stableDebt, uint256 varDebt, uint256 principalStable, uint256 scaledVar, , , , ) = DATA
            .getUserReserveData(C.USDC, user);
        (, , , , , uint256 stableRate, uint256 liqRate, uint40 stableUpdated, bool flag) = DATA.getUserReserveData(
            C.USDC,
            user
        );
        assertEq(aBal, IERC20(aUsdc).balanceOf(user), "USDC aToken balance");
        assertApproxEqAbs(aBal, 20_000e6, 1, "USDC aToken balance == supplied (aToken rounds down)");
        assertEq(stableDebt, 0, "stable debt");
        assertEq(varDebt, 0, "USDC var debt");
        assertEq(principalStable, 0, "principal stable");
        assertEq(scaledVar, 0, "scaled var");
        assertEq(stableRate, 0, "stable rate");
        assertGt(liqRate, 0, "USDC liquidity rate positive");
        assertEq(stableUpdated, 0, "stable updated");
        assertTrue(flag, "USDC flag on after supply");
    }

    function _checkWhypeReserveData() internal view {
        (address aWhype, address dWhype) = _tokens(C.WHYPE);
        (uint256 aBal, , uint256 varDebt, , uint256 scaledVar, , , , bool flag) = DATA.getUserReserveData(
            C.WHYPE,
            user
        );
        assertEq(aBal, IERC20(aWhype).balanceOf(user), "WHYPE aToken balance");
        assertEq(varDebt, IERC20(dWhype).balanceOf(user), "WHYPE debt token balance");
        assertApproxEqAbs(varDebt, 10e18, 1, "WHYPE variable debt == borrowed (debt rounds up)");
        assertGt(scaledVar, 0, "scaled variable debt");
        assertTrue(flag, "WHYPE flag on after supply");
    }

    // ------------------------------------------------------------------ Z2

    /// @notice Z2: getReserveTokensAddresses returns (aToken, 0x0, variableDebt)
    function test_Z2_getReserveTokensAddresses() public view {
        address[2] memory assets = [C.WHYPE, C.USDC];
        for (uint256 i; i < 2; ++i) {
            (address a, address s, address v) = DATA.getReserveTokensAddresses(assets[i]);
            assertTrue(a != address(0), "aToken");
            assertEq(s, address(0), "stable debt token is zero");
            assertTrue(v != address(0), "variable debt token");
            assertTrue(a != v, "distinct tokens");
        }
    }

    // ------------------------------------------------------------------ Z3

    /// @notice Z3: borrowing WHYPE against USDC collateral, plus supply, withdraw, repay, repayWithATokens, flag
    function test_Z3_whypeBorrowAgainstUsdc_fullFlow() public {
        _fund(C.USDC, 10_000e6);
        _fund(C.WHYPE, 1_000e18);
        (address aWhype, address dWhype) = _tokens(C.WHYPE);

        _supply(C.USDC, 10_000e6);
        _borrow(C.WHYPE, 20e18);
        assertEq(WHYPE.balanceOf(user), 1_000e18 + 20e18, "borrowed WHYPE received");
        assertApproxEqAbs(IERC20(dWhype).balanceOf(user), 20e18, 5, "debt token minted");

        // repay part with underlying
        vm.prank(user);
        uint256 repaid = POOL.repay(C.WHYPE, 5e18, VARIABLE, user);
        assertEq(repaid, 5e18, "repay returns amount");
        assertApproxEqAbs(IERC20(dWhype).balanceOf(user), 15e18, 5, "debt after repay");

        // supply WHYPE and repay with aTokens
        _supply(C.WHYPE, 100e18);
        vm.prank(user);
        repaid = POOL.repayWithATokens(C.WHYPE, 5e18, VARIABLE);
        assertEq(repaid, 5e18, "repayWithATokens returns amount");
        assertApproxEqAbs(IERC20(dWhype).balanceOf(user), 10e18, 5, "debt after repayWithATokens");
        assertApproxEqAbs(IERC20(aWhype).balanceOf(user), 95e18, 5, "aToken burnt by repayWithATokens");

        // collateral flag toggling on the WHYPE supply
        assertTrue(_flag(C.WHYPE), "flag on");
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.WHYPE, false);
        assertFalse(_flag(C.WHYPE), "flag off");
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.WHYPE, true);
        assertTrue(_flag(C.WHYPE), "flag on again");

        // withdraw
        vm.prank(user);
        uint256 w = POOL.withdraw(C.WHYPE, 40e18, user);
        assertEq(w, 40e18, "withdraw returns amount");
        assertApproxEqAbs(IERC20(aWhype).balanceOf(user), 55e18, 5, "aToken after withdraw");
    }

    /// @notice Z3: the same set of operations with USDC as the borrowed and supplied asset, WHYPE as collateral
    function test_Z3_usdcBorrowAgainstWhype_fullFlow() public {
        _fund(C.WHYPE, 1_000e18);
        _fund(C.USDC, 10_000e6);
        (address aUsdc, address dUsdc) = _tokens(C.USDC);

        _supply(C.WHYPE, 1_000e18);
        _borrow(C.USDC, 2_000e6);
        assertEq(USDC.balanceOf(user), 10_000e6 + 2_000e6, "borrowed USDC received");
        assertApproxEqAbs(IERC20(dUsdc).balanceOf(user), 2_000e6, 5, "USDC debt token minted");

        vm.prank(user);
        uint256 repaid = POOL.repay(C.USDC, 500e6, VARIABLE, user);
        assertEq(repaid, 500e6, "repay returns amount");

        _supply(C.USDC, 3_000e6);
        vm.prank(user);
        repaid = POOL.repayWithATokens(C.USDC, 500e6, VARIABLE);
        assertEq(repaid, 500e6, "repayWithATokens returns amount");
        assertApproxEqAbs(IERC20(dUsdc).balanceOf(user), 1_000e6, 5, "USDC debt after repays");
        assertApproxEqAbs(IERC20(aUsdc).balanceOf(user), 2_500e6, 5, "USDC aToken after repayWithATokens");

        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.USDC, false);
        assertFalse(_flag(C.USDC), "USDC flag off");
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.USDC, true);
        assertTrue(_flag(C.USDC), "USDC flag on");

        vm.prank(user);
        uint256 w = POOL.withdraw(C.USDC, 1_000e6, user);
        assertEq(w, 1_000e6, "USDC withdraw returns amount");
        assertApproxEqAbs(IERC20(aUsdc).balanceOf(user), 1_500e6, 5, "USDC aToken after withdraw");
    }

    // ------------------------------------------------------------------ Z4

    /// @notice Z4: the first supply from zero enables the collateral flag, a full withdrawal clears it
    function test_Z4_firstSupplyEnablesFlag_fullWithdrawClears() public {
        address[2] memory assets = [C.WHYPE, C.USDC];
        uint256[2] memory amounts = [uint256(100e18), uint256(1_000e6)];
        for (uint256 i; i < 2; ++i) {
            _fund(assets[i], amounts[i]);
            assertFalse(_flag(assets[i]), "flag off before first supply");
            _supply(assets[i], amounts[i]);
            assertTrue(_flag(assets[i]), "first supply enables the flag");
            vm.prank(user);
            POOL.withdraw(assets[i], type(uint256).max, user);
            assertFalse(_flag(assets[i]), "full withdrawal clears the flag");
        }
    }

    // ------------------------------------------------------------------ Z5

    /// @notice Z5: withdrawing a deposit WITHOUT the collateral flag while debt is open is not blocked and does not
    ///         change the health factor
    function test_Z5_withdrawNonCollateralWithDebt_healthFactorUnchanged() public {
        _fund(C.USDC, 10_000e6);
        _fund(C.WHYPE, 50e18);
        _supply(C.USDC, 10_000e6);
        _borrow(C.WHYPE, 20e18);
        _supply(C.WHYPE, 50e18);
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.WHYPE, false);
        assertFalse(_flag(C.WHYPE), "WHYPE deposit is not collateral");

        uint256 hfBefore = _hf();
        vm.prank(user);
        uint256 w = POOL.withdraw(C.WHYPE, 30e18, user);
        assertEq(w, 30e18, "withdraw not blocked");
        assertEq(_hf(), hfBefore, "health factor unchanged");
    }

    /// @notice Z5: the same while HF < 1 after a price move; withdrawing the collateral-flagged deposit is blocked
    function test_Z5_withdrawNonCollateralWithDebt_whileUnhealthy() public {
        _fund(C.USDC, 10_000e6);
        _fund(C.WHYPE, 50e18);
        _supply(C.USDC, 10_000e6);
        _borrow(C.WHYPE, 40e18);
        _supply(C.WHYPE, 50e18);
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.WHYPE, false);

        (, int256 hypePrice, , , ) = IPriceFeed(C.REDSTONE_HYPE_FEED).latestRoundData();
        _mockFeedPrice(C.REDSTONE_HYPE_FEED, hypePrice * 5);
        uint256 hfBefore = _hf();
        assertLt(hfBefore, 1e18, "HF below 1 after the price move");

        vm.prank(user);
        uint256 w = POOL.withdraw(C.WHYPE, type(uint256).max, user);
        assertApproxEqAbs(w, 50e18, 1, "non-collateral withdraw not blocked at HF < 1");
        assertEq(_hf(), hfBefore, "health factor unchanged");

        // contrast: a collateral-flagged deposit cannot be withdrawn at HF < 1
        (bool ok, bytes memory ret) = _revertData(abi.encodeCall(IHyperlendPool.withdraw, (C.USDC, 1e6, user)));
        assertFalse(ok, "collateral withdraw must revert at HF < 1");
        emit log_named_bytes("Z5 collateral withdraw revert data at HF<1", ret);
        assertGt(ret.length, 3, "revert carries a custom error");
    }

    // ------------------------------------------------------------------ Z6

    function _assertVirtualTracking(
        address asset_,
        address collateral_,
        uint256 sup_,
        uint256 bor_,
        uint256 wd_
    ) internal {
        (address aToken, ) = _tokens(asset_);
        _supply(collateral_, IERC20(collateral_).balanceOf(user) / 2);

        uint256 v0 = _virtual(asset_);
        emit log_named_uint(string.concat("Z6 virtual before, asset ", vm.toString(asset_)), v0);
        assertGt(v0, 0, "virtual balance positive");
        assertLe(v0, IERC20(asset_).balanceOf(aToken), "virtual <= underlying held by aToken");

        _supply(asset_, sup_);
        uint256 v1 = _virtual(asset_);
        assertEq(v1 - v0, sup_, "virtual grows by supply amount");

        _borrow(asset_, bor_);
        uint256 v2 = _virtual(asset_);
        assertEq(v1 - v2, bor_, "virtual falls by borrow amount");

        vm.prank(user);
        POOL.withdraw(asset_, wd_, user);
        uint256 v3 = _virtual(asset_);
        assertEq(v2 - v3, wd_, "virtual falls by withdraw amount");
        assertLe(v3, IERC20(asset_).balanceOf(aToken), "virtual <= underlying held by aToken after ops");

        vm.prank(user);
        POOL.repay(asset_, bor_, VARIABLE, user);
        uint256 v4 = _virtual(asset_);
        assertEq(v4 - v3, bor_, "virtual grows by repay amount");
    }

    /// @notice Z6: getVirtualUnderlyingBalance tracks liquidity for WHYPE
    function test_Z6_virtualUnderlyingBalance_whype() public {
        _fund(C.USDC, 200_000e6);
        _fund(C.WHYPE, 1_000e18);
        // _assertVirtualTracking supplies half of the collateral balance; keep WHYPE out of it
        deal(C.WHYPE, user, 0);
        deal(C.WHYPE, user, 1_000e18);
        _assertVirtualTracking(C.WHYPE, C.USDC, 500e18, 50e18, 200e18);
    }

    /// @notice Z6: getVirtualUnderlyingBalance tracks liquidity for USDC
    function test_Z6_virtualUnderlyingBalance_usdc() public {
        _fund(C.WHYPE, 4_000e18);
        _fund(C.USDC, 100_000e6);
        _assertVirtualTracking(C.USDC, C.WHYPE, 50_000e6, 5_000e6, 20_000e6);
    }

    // ------------------------------------------------------------------ Z7

    /// @notice Z7: the RedStone feeds expose decimals() and latestRoundData() and work as PriceOracleMiddleware sources
    function test_Z7_redstoneFeedsAsPriceOracleMiddlewareSources() public {
        address[2] memory feeds = [C.REDSTONE_HYPE_FEED, C.REDSTONE_USDC_FEED];
        for (uint256 i; i < 2; ++i) {
            assertEq(IPriceFeed(feeds[i]).decimals(), 8, "feed decimals");
            (, int256 p, , uint256 updatedAt, ) = IPriceFeed(feeds[i]).latestRoundData();
            assertGt(p, 0, "feed price positive");
            assertGt(updatedAt, 0, "feed updatedAt set");
            emit log_named_uint(
                string.concat("Z7 feed age seconds ", vm.toString(feeds[i])),
                block.timestamp - updatedAt
            );
        }

        address oracleOwner = makeAddr("oracleOwner");
        PriceOracleMiddleware mw = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(oracleOwner, address(0));
        vm.startPrank(oracleOwner);
        mw.addSource(C.WHYPE, C.REDSTONE_HYPE_FEED);
        mw.addSource(C.USDC, C.REDSTONE_USDC_FEED);
        vm.stopPrank();

        (uint256 hypePrice, uint256 hypeDec) = mw.getAssetPrice(C.WHYPE);
        (uint256 usdcPrice, uint256 usdcDec) = mw.getAssetPrice(C.USDC);
        (, int256 rawHype, , , ) = IPriceFeed(C.REDSTONE_HYPE_FEED).latestRoundData();
        (, int256 rawUsdc, , , ) = IPriceFeed(C.REDSTONE_USDC_FEED).latestRoundData();
        emit log_named_uint("Z7 middleware HYPE price", hypePrice);
        emit log_named_uint("Z7 middleware USDC price", usdcPrice);
        assertEq(hypeDec, 18, "middleware decimals");
        assertEq(usdcDec, 18, "middleware decimals");
        assertEq(hypePrice, uint256(rawHype) * 1e10, "HYPE normalised to 18 decimals");
        assertEq(usdcPrice, uint256(rawUsdc) * 1e10, "USDC normalised to 18 decimals");
    }

    // ------------------------------------------------------------------ Z8

    /// @notice Z8: a minimal PlasmaVault deploys on the HyperEVM fork under forge
    function test_Z8_minimalPlasmaVaultDeploys() public {
        address atomist = makeAddr("atomist");
        PriceOracleMiddleware mw = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(atomist, address(0));
        vm.startPrank(atomist);
        mw.addSource(C.WHYPE, C.REDSTONE_HYPE_FEED);
        mw.addSource(C.USDC, C.REDSTONE_USDC_FEED);
        vm.stopPrank();

        uint256 gasBefore = gasleft();
        (PlasmaVault vault, address withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: C.USDC,
                underlyingTokenName: "USDC",
                priceOracleMiddleware: address(mw),
                atomist: atomist
            })
        );
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint(
            "Z8 minimal vault deploy gas (whole helper, incl. base, access and withdraw managers)",
            gasUsed
        );

        assertEq(IERC4626(address(vault)).asset(), C.USDC, "vault asset");
        assertEq(vault.totalSupply(), 0, "empty vault");
        assertTrue(withdrawManager != address(0), "withdraw manager");
    }

    // ------------------------------------------------------------------ Z9

    /// @notice Z9: setUserUseReserveAsCollateral(asset, false) when the flag is already off, and with zero balance
    function test_Z9_setCollateralFlag_edgeCases() public {
        _fund(C.WHYPE, 10e18);

        // never supplied: zero balance
        (bool okFalse, bytes memory retFalse) = _revertData(
            abi.encodeCall(IHyperlendPool.setUserUseReserveAsCollateral, (C.WHYPE, false))
        );
        assertTrue(okFalse, "zero balance, flag off -> set false is a no-op");
        assertEq(retFalse.length, 0, "no return data");
        (bool okTrue, bytes memory retTrue) = _revertData(
            abi.encodeCall(IHyperlendPool.setUserUseReserveAsCollateral, (C.WHYPE, true))
        );
        assertFalse(okTrue, "zero balance, set true reverts");
        assertEq(bytes4(retTrue), UnderlyingBalanceZero.selector, "reverts with UnderlyingBalanceZero");

        // balance > 0, flag already off
        _supply(C.WHYPE, 10e18);
        vm.prank(user);
        POOL.setUserUseReserveAsCollateral(C.WHYPE, false);
        assertFalse(_flag(C.WHYPE), "flag off");
        (bool okAgain, bytes memory retAgain) = _revertData(
            abi.encodeCall(IHyperlendPool.setUserUseReserveAsCollateral, (C.WHYPE, false))
        );
        assertTrue(okAgain, "flag already off, set false is a no-op");
        assertEq(retAgain.length, 0, "no return data");
        assertFalse(_flag(C.WHYPE), "flag still off");
    }

    // ------------------------------------------------------------------ Z10

    /// @notice Z10: repay with type(uint256).max repays all debt and pulls exactly that much
    function test_Z10_repayMax_repaysAllDebtPullsExactly() public {
        _fund(C.USDC, 10_000e6);
        _fund(C.WHYPE, 100e18);
        _supply(C.USDC, 10_000e6);
        _borrow(C.WHYPE, 25e18);
        (, address dWhype) = _tokens(C.WHYPE);

        uint256 debt = IERC20(dWhype).balanceOf(user);
        assertApproxEqAbs(debt, 25e18, 1, "debt before");
        uint256 balBefore = WHYPE.balanceOf(user);

        vm.prank(user);
        uint256 repaid = POOL.repay(C.WHYPE, type(uint256).max, VARIABLE, user);

        assertEq(repaid, debt, "returned amount equals the debt");
        assertEq(balBefore - WHYPE.balanceOf(user), debt, "pulled exactly the debt");
        assertEq(IERC20(dWhype).balanceOf(user), 0, "no debt left");
    }

    // ------------------------------------------------------------------ Z11

    /// @notice Z11: which feed function the Hyperlend oracle reads, so the vault price and the Hyperlend price can be
    ///         mocked independently
    function test_Z11_hyperlendOracleFeedFunction() public {
        IHyperlendOracleProbe oracle = IHyperlendOracleProbe(C.HYPERLEND_ORACLE);
        uint256 base = oracle.getAssetPrice(C.WHYPE);
        (, int256 raw, , , ) = IPriceFeed(C.REDSTONE_HYPE_FEED).latestRoundData();
        assertEq(base, uint256(raw), "oracle price equals feed price at 8 decimals");
        assertEq(uint256(ILegacyFeedProbe(C.REDSTONE_HYPE_FEED).latestAnswer()), base, "latestAnswer equals too");

        // 1. mock only latestRoundData
        vm.mockCall(
            C.REDSTONE_HYPE_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), raw * 2, block.timestamp, block.timestamp, uint80(1))
        );
        uint256 afterRound = oracle.getAssetPrice(C.WHYPE);
        emit log_named_uint("Z11 oracle price after mocking only latestRoundData (x2)", afterRound);
        vm.clearMockedCalls();

        // 2. mock only latestAnswer
        vm.mockCall(
            C.REDSTONE_HYPE_FEED,
            abi.encodeWithSelector(ILegacyFeedProbe.latestAnswer.selector),
            abi.encode(raw * 3)
        );
        uint256 afterAnswer = oracle.getAssetPrice(C.WHYPE);
        emit log_named_uint("Z11 oracle price after mocking only latestAnswer (x3)", afterAnswer);
        (, int256 roundAfterAnswerMock, , , ) = IPriceFeed(C.REDSTONE_HYPE_FEED).latestRoundData();
        assertEq(roundAfterAnswerMock, raw, "latestRoundData is untouched by the latestAnswer mock");
        vm.clearMockedCalls();

        assertEq(afterRound, base, "Hyperlend oracle does NOT read latestRoundData");
        assertEq(afterAnswer, uint256(raw) * 3, "Hyperlend oracle reads latestAnswer");
    }

    // ------------------------------------------------------------------ Z12

    /// @notice Z12: forge-std deal works for WHYPE and USDC
    function test_Z12_dealWorksForWhypeAndUsdc() public {
        deal(C.WHYPE, user, 123e18);
        deal(C.USDC, user, 456e6);
        assertEq(WHYPE.balanceOf(user), 123e18, "WHYPE dealt");
        assertEq(USDC.balanceOf(user), 456e6, "USDC dealt");
    }
}
