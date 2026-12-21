// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusOracle} from "./VenusTestInterfaces.sol";

/// @title VenusGrowthBelowMinimumForkTest
/// @notice IL-9833: an account below the minimum health factor may not grow its debt, even at an unchanged health
///         factor. Without that rule the ALPHA could pin a low starting point with a dust borrow, add the idle funds of
///         the vault as collateral and borrow against them at the same low health factor, so the debt (and the loss of
///         one liquidation) grows many times while the ratio check sees "not worse".
/// @dev Position: USDT collateral, BTCB debt (the borrowed BTCB stays idle in the vault). BTCB then rises 12% for
///      Venus (oracle mocks) and for the vault (middleware): the health factor falls to about 1.035, below the
///      minimum 1.15 and above the liquidation point. Single test, no time travel.
contract VenusGrowthBelowMinimumForkTest is VenusForkTestBase {
    uint256 private constant MIN_HF = 1.15e18;
    uint256 private constant DUST_BTCB = 1e14;

    uint256 private _btcPrice0;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 59;
    }

    function testDebtCannotGrowBelowTheMinimumAtAnUnchangedHealthFactor() public {
        assertEq(_minHealthFactor(), MIN_HF, "minimum of the test base");
        IVenusOracle oracle = IVenusOracle(COMPTROLLER.oracle());
        _btcPrice0 = oracle.getUnderlyingPrice(C.V_BTC);
        uint256 usdtPrice = oracle.getUnderlyingPrice(C.V_USDT);

        // a small position at the minimum: 10,000 USDT of the 100,000 deposit as collateral, BTCB debt at 1.16
        _supply(C.USDT, 10_000e18);
        _enable(C.V_USDT);
        _borrow(C.BTCB, (10_000e18 * usdtPrice * 69) / (100 * _btcPrice0));
        (uint256 hfOpen, ) = _venusHealthFactor();
        assertGe(hfOpen, MIN_HF, "opened at the minimum");

        // BTCB rises 12%: below the minimum, above the liquidation point
        _setBtcPrice(112);
        (uint256 hf0, uint256 debt0) = _venusHealthFactor();
        assertLt(hf0, 1.05e18, "below the minimum after the move");
        assertGt(hf0, 1e18, "not liquidatable");

        // a plain borrow below the minimum lowers the health factor and is refused
        FuseAction[] memory plain = new FuseAction[](1);
        plain[0] = _borrowAction(C.BTCB, DUST_BTCB);
        vm.prank(TestAddresses.ALPHA);
        vm.expectPartialRevert(MoonwellPositionLib.MoonwellHealthFactorTooLow.selector);
        vault.execute(plain);

        // dust borrow first (pins the low starting point), then the idle USDT as collateral, then a borrow sized to
        // end at the starting health factor: about ten times the debt at a ratio that is not lower
        uint256 idleUsdt = IERC20(C.USDT).balanceOf(address(vault));
        (, uint256 collateralFactor, , , , , ) = COMPTROLLER.markets(C.V_USDT);
        uint256 weightedAfter = (collateralFactor * (((_supplied(C.V_USDT) + idleUsdt) * usdtPrice) / 1e18)) / 1e18;
        uint256 targetDebtUsd = (weightedAfter * 1e18) / hf0;
        assertGt(targetDebtUsd, 9 * debt0, "the planned debt is about tenfold");
        uint256 bigBorrow = ((targetDebtUsd - debt0) * 999 * 1e18) / (1000 * oracle.getUnderlyingPrice(C.V_BTC)) -
            DUST_BTCB;

        uint256 debtBtcbBefore = _debt(C.V_BTC);
        FuseAction[] memory growth = new FuseAction[](3);
        growth[0] = _borrowAction(C.BTCB, DUST_BTCB);
        growth[1] = _supplyAction(C.USDT, idleUsdt);
        growth[2] = _borrowAction(C.BTCB, bigBorrow);
        vm.prank(TestAddresses.ALPHA);
        vm.expectPartialRevert(MoonwellPositionLib.MoonwellHealthFactorTooLow.selector);
        vault.execute(growth);
        assertEq(_debt(C.V_BTC), debtBtcbBefore, "the debt did not grow");

        // control: the same growth that ends at or above the minimum is accepted
        uint256 healthyBorrow = ((((weightedAfter * 1e18) / 1.2e18) - debt0) * 1e18) /
            oracle.getUnderlyingPrice(C.V_BTC);
        FuseAction[] memory healthyGrowth = new FuseAction[](2);
        healthyGrowth[0] = _supplyAction(C.USDT, idleUsdt);
        healthyGrowth[1] = _borrowAction(C.BTCB, healthyBorrow);
        _exec(healthyGrowth);
        (uint256 hf1, uint256 debt1) = _venusHealthFactor();
        assertGe(hf1, MIN_HF, "ends at or above the minimum");
        assertGt(debt1, 8 * debt0, "the debt grew eightfold");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Sets the BTCB price for Venus and for the vault to `percent_` of the fork price
    function _setBtcPrice(uint256 percent_) private {
        address oracle = COMPTROLLER.oracle();
        uint256 price = (_btcPrice0 * percent_) / 100;
        vm.mockCall(oracle, abi.encodeCall(IVenusOracle.getUnderlyingPrice, (C.V_BTC)), abi.encode(price));
        vm.mockCall(oracle, abi.encodeCall(IVenusOracle.getPrice, (C.BTCB)), abi.encode(price));
        _setVaultPrice(C.BTCB, price / 1e10);
    }

    /// @dev Health factor as the library computes it, (debt + liquidity - shortfall) / debt, with the BTCB debt only
    function _venusHealthFactor() private returns (uint256 hf_, uint256 debtUsd_) {
        debtUsd_ = (_debt(C.V_BTC) * IVenusOracle(COMPTROLLER.oracle()).getUnderlyingPrice(C.V_BTC)) / 1e18;
        (uint256 error, uint256 liquidity, uint256 shortfall) = COMPTROLLER.getAccountLiquidity(address(vault));
        assertEq(error, 0, "getAccountLiquidity error");
        hf_ = ((debtUsd_ + liquidity - shortfall) * 1e18) / debtUsd_;
    }
}
