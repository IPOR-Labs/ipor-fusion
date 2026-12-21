// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken, IVenusInterestRateModel} from "./VenusTestInterfaces.sol";

/// @notice Shared setup of the accrual failure suites: USDT and BTCB supplied and entered as collateral, then the vBTC
///         market breaks (its rate model answers above the maximum, so `accrueInterest` reverts) and the atomist takes
///         vBTC out of the substrates of market 64, so the valuation of the market works again.
/// @dev Contains no tests.
abstract contract VenusAccrualFailureSetup is VenusForkTestBase {
    string internal constant ACCRUAL_FAILURE = "borrow rate is absurdly high";

    uint256 internal constant SUPPLIED_USDT = 50_000e18;
    uint256 internal constant EXIT_USDT = 1_000e18;

    function _openCollateral() internal {
        _supply(C.USDT, SUPPLIED_USDT);
        _enable(C.V_USDT);
        deal(C.BTCB, address(vault), 1e18);
        _supply(C.BTCB, 1e18);
        _enable(C.V_BTC);
    }

    function _breakVBtcAndRevokeIt() internal {
        vm.mockCall(
            IVenusVToken(C.V_BTC).interestRateModel(),
            abi.encodeWithSelector(IVenusInterestRateModel.getBorrowRate.selector),
            abi.encode(uint256(1e18))
        );
        _roll(1);
        vm.expectRevert(bytes(ACCRUAL_FAILURE));
        IVenusVToken(C.V_BTC).accrueInterest();

        bytes32[] memory substrates = new bytes32[](3);
        substrates[0] = _b(C.V_USDT);
        substrates[1] = _b(C.V_USDC);
        substrates[2] = _b(C.V_WBNB);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).grantMarketSubstrates(MARKET, substrates);
        _refresh();
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC is still entered");
    }
}

/// @title VenusAccrualFailureDebtFreeExitForkTest
/// @notice IL-9833: a vault without debt is not blocked by an entered market whose interest accrual reverts. Without
///         any stored borrow the position read returns before accruing anything, so the ALPHA exit of healthy
///         collateral, its disable and the instant withdraw of that collateral all work.
/// @dev Single test: it moves blocks.
contract VenusAccrualFailureDebtFreeExitForkTest is VenusAccrualFailureSetup {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 60;
    }

    function testDebtFreeVaultExitsCollateralWhileAnEnteredMarketCannotAccrue() public {
        _openCollateral();
        _breakVBtcAndRevokeIt();

        // ALPHA exit of the healthy USDT collateral
        uint256 suppliedBefore = _supplied(C.V_USDT);
        _withdraw(C.USDT, EXIT_USDT);
        assertApproxEqAbs(_supplied(C.V_USDT), suppliedBefore - EXIT_USDT, 1e10, "USDT withdrawn by the ALPHA");

        // instant withdraw of the USDT collateral for a user
        InstantWithdrawalFusesParamsStruct[] memory entries = new InstantWithdrawalFusesParamsStruct[](1);
        entries[0] = _instantEntry(address(supplyFuse), C.USDT);
        _configInstantWithdraw(entries);
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));
        uint256 request = idle + 10_000e18;
        suppliedBefore = _supplied(C.V_USDT);
        vm.prank(TestAddresses.USER);
        vault.withdraw(request, TestAddresses.USER, TestAddresses.USER);
        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), request, "the user is paid");
        assertApproxEqAbs(_supplied(C.V_USDT), suppliedBefore - 10_000e18, 1e10, "paid from the USDT collateral");

        // disable of the USDT collateral
        _disable(C.V_USDT);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT disabled");
        assertEq(IVenusVToken(C.V_USDT).borrowBalanceStored(address(vault)), 0, "still no debt");
    }
}

/// @title VenusAccrualFailureIndebtedExitForkTest
/// @notice IL-9833: with debt every entered market must accrue before the position is read, so a health-lowering
///         action reverts with the reason of the venue while one entered market cannot accrue. The way out: a repay is
///         never checked, so the ALPHA repays all debt and then exits the collateral.
/// @dev Single test: it moves blocks.
contract VenusAccrualFailureIndebtedExitForkTest is VenusAccrualFailureSetup {
    uint256 private constant BORROW_USDC = 5_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 61;
    }

    function testIndebtedVaultRepaysThenExitsWhileAnEnteredMarketCannotAccrue() public {
        _openCollateral();
        _borrow(C.USDC, BORROW_USDC);
        _breakVBtcAndRevokeIt();

        // with debt the position read accrues every entered market and the broken one reverts
        _expectExecRevertText(ACCRUAL_FAILURE, address(supplyFuse), _withdrawAction(C.USDT, EXIT_USDT).data);

        // repay all debt (never checked), then the exit works
        uint256 debt = _debt(C.V_USDC);
        deal(C.USDC, address(vault), debt);
        _repay(C.USDC, debt);
        assertEq(IVenusVToken(C.V_USDC).borrowBalanceStored(address(vault)), 0, "debt repaid");

        uint256 suppliedBefore = _supplied(C.V_USDT);
        _withdraw(C.USDT, EXIT_USDT);
        assertApproxEqAbs(_supplied(C.V_USDT), suppliedBefore - EXIT_USDT, 1e10, "USDT withdrawn after the repay");
        _disable(C.V_USDT);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT disabled");
    }
}
