// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {FusesLib} from "../../../contracts/libraries/FusesLib.sol";
import {MoonwellBalanceFuse} from "../../../contracts/fuses/moonwell/MoonwellBalanceFuse.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {IVenusVToken, IVenusOracle} from "./VenusTestInterfaces.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {BalanceFuseWithoutHealthCheck} from "./VenusTestMocks.sol";

/// @title VenusBalanceForkTest
/// @notice IL-9833. Valuation of market 64 (`MoonwellBalanceFuse` on the Venus core pool): the floor at zero, the
///         `max(0, C + F - D)` formula, isolation from market 7 and from idle USDT, and a granted vToken
///         without a price source.
/// @dev The underwater state is produced by replacing the BTCB price source of the VAULT middleware with a fixed feed
///      while Venus keeps its own prices: the test pins the valuation floor, not a Venus liquidation.
contract VenusBalanceForkTest is VenusForkTestBase {
    uint256 internal constant COLLATERAL_BTCB = 1e18;
    uint256 internal constant DEBT_USDT = 20_000e18;
    uint256 internal constant FREE_SUPPLY_USDC = 15_000e18;
    /// @dev Cheap BTCB: 1 BTCB is worth 1 000 USD in the vault middleware (8 decimals)
    uint256 internal constant CHEAP_BTCB_PRICE = 1_000e8;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 47;
    }

    // ------------------------------------------------------------------ underwater account

    function testUnderwaterAccountIsValuedAtZeroWithoutRevert() public {
        _openPosition(COLLATERAL_BTCB, DEBT_USDT);
        _refresh();
        assertGt(_marketBalance(), 0, "healthy account has a positive value");
        _assertNavMatchesVenus("healthy");

        _setVaultPrice(C.BTCB, CHEAP_BTCB_PRICE);

        // C = 1 000 USD, D = about 20 000 USD: the raw net value is negative
        uint256 collateralValue = (_supplied(C.V_BTC) * _price(C.BTCB)) / 1e18;
        uint256 debtValue = (_debt(C.V_USDT) * _price(C.USDT)) / 1e18;
        assertLt(collateralValue, debtValue, "raw net value is negative");

        // the explicit refresh does not revert and returns zero
        _refresh();
        assertEq(_marketBalance(), 0, "underwater account is valued at zero after a refresh");

        // an execute (which refreshes market 64 after the action) does not revert either
        _repay(C.USDT, 1e18);
        assertEq(_marketBalance(), 0, "underwater account is valued at zero after an execute");
        _assertNavMatchesVenus("underwater");

        // the value is back once the price source is restored
        _restoreBtcbFeed();
        _refresh();
        assertGt(_marketBalance(), 0, "value is back after the price is restored");
        _assertNavMatchesVenus("restored");
    }

    /// @dev the balance fuse sums every granted vToken of the account, so supply that is NOT entered as
    ///      collateral (F) still offsets the debt: `max(0, C + F - D)`. The alternative formula that floors the
    ///      collateral side separately, `F + max(0, C - D)`, would value this account at about 15 000 USD (the free supply); Pete decided to
    ///      keep the existing formula (README advises against free supply next to debt).
    function testUnderwaterAccountWithFreeSupplyIsValuedAtZero() public {
        _openPosition(COLLATERAL_BTCB, DEBT_USDT);
        deal(C.USDC, address(vault), FREE_SUPPLY_USDC);
        _supply(C.USDC, FREE_SUPPLY_USDC);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC is not entered");

        _setVaultPrice(C.BTCB, CHEAP_BTCB_PRICE);
        _refresh();

        uint256 collateralValue = (_supplied(C.V_BTC) * _price(C.BTCB)) / 1e18;
        uint256 freeValue = (_supplied(C.V_USDC) * _price(C.USDC)) / 1e18;
        uint256 debtValue = (_debt(C.V_USDT) * _price(C.USDT)) / 1e18;
        // C + F - D is negative (about 1 000 + 15 000 - 20 000 = -4 000 USD)
        assertLt(collateralValue + freeValue, debtValue, "raw net value C + F - D is negative");
        // the alternative formula F + max(0, C - D) would be F, about 15 000 USDT (logged for the record)
        emit log_named_decimal_uint("alternative formula F + max(0, C - D)", (freeValue * 1e18) / _price(C.USDT), 18);
        // the free supply alone is a positive value, so the zero below is the formula and not an empty account
        assertGt(freeValue, 0, "the free supply is worth something");

        assertEq(_marketBalance(), 0, "max(0, C + F - D) is zero");
        _assertNavMatchesVenus("underwater with free supply");
    }

    function testSolventAccountWithFreeSupplyIsValuedAtSupplyMinusDebt() public {
        _openPosition(COLLATERAL_BTCB, DEBT_USDT);
        deal(C.USDC, address(vault), FREE_SUPPLY_USDC);
        _supply(C.USDC, FREE_SUPPLY_USDC);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC is not entered");
        _refresh();

        uint256 supplyValue = (_supplied(C.V_BTC) * _price(C.BTCB) + _supplied(C.V_USDC) * _price(C.USDC)) / 1e18;
        uint256 debtValue = (_debt(C.V_USDT) * _price(C.USDT)) / 1e18;
        assertGt(supplyValue, debtValue, "the account is solvent");
        uint256 expected = ((supplyValue - debtValue) * 1e18) / _price(C.USDT);
        assertApproxEqAbs(_marketBalance(), expected, VALUE_TOLERANCE, "value is supply minus debt");
        _assertNavMatchesVenus("solvent with free supply");
    }

    function testUnderwaterVenusAccountDoesNotReduceOtherMarketsOrIdle() public {
        _openPosition(COLLATERAL_BTCB, DEBT_USDT);
        // USDC held outside Venus is a market 7 position
        deal(C.USDC, address(vault), 5_000e18);
        _refreshMarket(ERC20_MARKET);

        uint256 market7Before = vault.totalAssetsInMarket(ERC20_MARKET);
        uint256 idleBefore = IERC20(C.USDT).balanceOf(address(vault));
        assertGt(market7Before, 0, "market 7 is positive before the price change");
        assertGt(idleBefore, 0, "idle USDT is positive before the price change");

        _setVaultPrice(C.BTCB, CHEAP_BTCB_PRICE);
        _refresh();

        assertEq(_marketBalance(), 0, "market 64 is zero");
        assertEq(vault.totalAssetsInMarket(ERC20_MARKET), market7Before, "market 7 is unchanged");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore, "idle USDT is unchanged");
        assertApproxEqAbs(
            vault.totalAssets(),
            idleBefore + market7Before,
            TOTALS_TOLERANCE,
            "total assets are idle plus market 7"
        );
    }

    // ------------------------------------------------------------------ vToken without a price source

    function testGrantedVTokenWithoutPriceSourceBlocksRefresh() public {
        deal(C.BTCB, address(vault), COLLATERAL_BTCB);
        _supply(C.BTCB, COLLATERAL_BTCB);
        _refresh();
        uint256 before_ = _marketBalance();
        assertGt(before_, 0, "position has a value");

        // vETH is a core pool market; ETH has no source in the vault middleware
        address[] memory granted = new address[](5);
        granted[0] = C.V_USDT;
        granted[1] = C.V_USDC;
        granted[2] = C.V_BTC;
        granted[3] = C.V_WBNB;
        granted[4] = C.V_ETH;
        _grantSubstrates(granted);

        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnsupportedAsset.selector));
        _refresh();
        assertEq(_marketBalance(), before_, "a failed refresh leaves the cached value untouched");

        // the refresh after every `execute` hits the same revert, so an ALPHA action on market 64 (an exit of BTCB) is refused
        _expectExecRevert(
            abi.encodeWithSelector(IPriceOracleMiddleware.UnsupportedAsset.selector),
            address(supplyFuse),
            _withdrawAction(C.BTCB, COLLATERAL_BTCB).data
        );
        assertEq(_marketBalance(), before_, "a refused execute leaves the cached value untouched");

        // a fixed feed for ETH unblocks the refresh
        _setVaultPrice(C.ETH, 3_000e8);
        _refresh();
        assertApproxEqAbs(_marketBalance(), before_, VALUE_TOLERANCE, "value is unchanged after the source is added");
        _assertNavMatchesVenus("after the price source was added");
    }

    // ------------------------------------------------------------------ balance fuse migration

    /// @dev A vault that holds a live position behind a balance fuse without the end-of-execute check: the
    ///      `removeBalanceFuse` step of a swap is refused with the exact error while the market holds value.
    function testRemoveBalanceFuseRevertsWithActivePosition() public {
        BalanceFuseWithoutHealthCheck oldFuse = _openUnderPlainBalanceFuse();
        uint256 valueBefore = _marketBalance();

        vm.prank(TestAddresses.FUSE_MANAGER);
        (bool removed, bytes memory data) = address(vault).call(
            abi.encodeCall(IPlasmaVaultGovernance.removeBalanceFuse, (MARKET, address(oldFuse)))
        );
        assertFalse(removed, "removeBalanceFuse reverts with a live position");
        assertEq(data.length, 4 + 3 * 32, "revert data is the selector and three words");
        uint256 reportedUsd;
        assembly {
            reportedUsd := mload(add(data, 0x64))
        }
        assertEq(
            data,
            abi.encodeWithSelector(
                FusesLib.BalanceFuseNotReadyToRemove.selector,
                MARKET,
                address(oldFuse),
                reportedUsd
            ),
            "selector, market, fuse and value"
        );
        assertApproxEqRel(
            reportedUsd,
            (valueBefore * _price(C.USDT)) / 1e18,
            1e15,
            "the reported value is the position value in USD"
        );
        assertTrue(
            IPlasmaVaultGovernance(address(vault)).isBalanceFuseSupported(MARKET, address(oldFuse)),
            "old fuse is still registered"
        );
        assertEq(_marketBalance(), valueBefore, "the cached value is untouched by the refused removal");
    }

    /// @dev The migration step that works: one in-place `addBalanceFuse` of the same market. The value and the NAV
    ///      stay, and the end-of-execute check of `MoonwellBalanceFuse` is active from the next execute.
    function testInPlaceBalanceFuseReplacementKeepsValueAndRunsFinalCheck() public {
        BalanceFuseWithoutHealthCheck oldFuse = _openUnderPlainBalanceFuse();
        uint256 valueBefore = _marketBalance();
        uint256 totalBefore = vault.totalAssets();
        uint256 dip = _usdcForTotalDebtRatio(0.74e18);

        // the old fuse has no final check: a dip below the minimum inside one execute is refused at the borrow
        FuseAction[] memory dipAndRepay = new FuseAction[](2);
        dipAndRepay[0] = _borrowAction(C.USDC, dip);
        dipAndRepay[1] = _repayAction(C.USDC, dip);
        vm.expectPartialRevert(MoonwellPositionLib.MoonwellHealthFactorTooLow.selector);
        vm.prank(TestAddresses.ALPHA);
        vault.execute(dipAndRepay);

        MoonwellBalanceFuse newFuse = new MoonwellBalanceFuse(MARKET);
        _setBalanceFuse(address(newFuse));
        assertTrue(
            IPlasmaVaultGovernance(address(vault)).isBalanceFuseSupported(MARKET, address(newFuse)),
            "new fuse is registered"
        );
        assertFalse(
            IPlasmaVaultGovernance(address(vault)).isBalanceFuseSupported(MARKET, address(oldFuse)),
            "old fuse is replaced"
        );

        _refresh();
        assertApproxEqAbs(_marketBalance(), valueBefore, VALUE_TOLERANCE, "market 64 value is unchanged");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "NAV is unchanged");
        _assertNavMatchesVenus("after the in-place replacement");

        // the end-of-execute check is active: the same dip inside one execute now passes
        _exec(dipAndRepay);
        assertGe(_healthFactor(), 1.15e18, "the account ends above the minimum");

        // a borrow that ends below the minimum and lower is refused at the end of the execute, with the final position
        FuseAction[] memory single = new FuseAction[](1);
        single[0] = _borrowAction(C.USDC, dip);
        _execExpectRevertData(single, _tooLowDataAfterBorrow(dip));
        assertEq(_debt(C.V_USDC), 0, "the refused execute left no debt");
        assertApproxEqAbs(_marketBalance(), valueBefore, VALUE_TOLERANCE, "value is unchanged after the refusal");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev USDC amount that brings the total debt of the vault to `ratio_` of its entered BTCB collateral at Venus
    ///      prices (the position from `_openPosition` is the only one)
    function _usdcForTotalDebtRatio(uint256 ratio_) private returns (uint256) {
        IVenusOracle oracle = IVenusOracle(COMPTROLLER.oracle());
        uint256 collateralUsd = (_supplied(C.V_BTC) * oracle.getUnderlyingPrice(C.V_BTC)) / 1e18;
        (uint256 debtUsd, ) = _position();
        return ((((collateralUsd * ratio_) / 1e18) - debtUsd) * 1e18) / oracle.getUnderlyingPrice(C.V_USDC);
    }

    /// @dev Registers a balance fuse without the end-of-execute check on market 64 (in place), opens the position and
    ///      refreshes the market
    function _openUnderPlainBalanceFuse() private returns (BalanceFuseWithoutHealthCheck oldFuse_) {
        oldFuse_ = new BalanceFuseWithoutHealthCheck(MARKET, address(balanceFuse));
        _setBalanceFuse(address(oldFuse_));
        _openPosition(COLLATERAL_BTCB, DEBT_USDT);
        _refresh();
        assertGt(_marketBalance(), 0, "the position has a value");
    }

    /// @dev Revert data of the final check after `borrow_` USDC on top of the open position: the debt and the Venus
    ///      liquidity of the replayed borrow, read inside a snapshot
    function _tooLowDataAfterBorrow(uint256 borrow_) private returns (bytes memory) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(address(vault));
        assertEq(IVenusVToken(C.V_USDC).borrow(borrow_), 0, "replayed borrow");
        (uint256 debtUsd, ) = _position();
        (bool ok, bytes memory liquidityData) = C.COMPTROLLER.staticcall(
            abi.encodeWithSignature("getAccountLiquidity(address)", address(vault))
        );
        assertTrue(ok, "getAccountLiquidity() call");
        (uint256 errorCode, uint256 liquidityUsd, uint256 shortfallUsd) = abi.decode(
            liquidityData,
            (uint256, uint256, uint256)
        );
        assertEq(errorCode, 0, "getAccountLiquidity error");
        assertEq(shortfallUsd, 0, "above the Venus limit: only the minimum refuses it");
        vm.revertToState(snapshot);
        return
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd,
                liquidityUsd,
                _minHealthFactor()
            );
    }

    /// @dev Supplies `collateral_` BTCB, enters vBTC and borrows `borrow_` USDT through the fuses
    function _openPosition(uint256 collateral_, uint256 borrow_) private {
        deal(C.BTCB, address(vault), collateral_);
        _supply(C.BTCB, collateral_);
        _enable(C.V_BTC);
        _borrow(C.USDT, borrow_);
    }

    /// @dev Puts the original Chainlink BTC / USD feed back as the BTCB source of the vault middleware
    function _restoreBtcbFeed() private {
        address[] memory assets = _one(C.BTCB);
        address[] memory sources = _one(C.CL_BTC);
        vm.prank(TestAddresses.ATOMIST);
        middleware.setAssetsPricesSources(assets, sources);
    }
}
