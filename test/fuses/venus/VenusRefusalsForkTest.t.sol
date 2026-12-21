// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    MoonwellSupplyFuse,
    MoonwellSupplyFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {MoonwellSupplyFuseExitData} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @title VenusRefusalsForkTest
/// @notice IL-9833. Refusals of the Venus core pool as seen through the Moonwell fuses (market 64):
///         every operation Venus refuses reverts the whole `execute` with the Venus revert text and leaves the
///         position untouched. Reads keep working while actions are paused.
contract VenusRefusalsForkTest is VenusForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 46;
    }

    function _borrowData(address asset_, uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(MoonwellBorrowFuse.enter, (MoonwellBorrowFuseEnterData(asset_, amount_)));
    }

    function _repayData(address asset_, uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(MoonwellBorrowFuse.exit, (MoonwellBorrowFuseExitData(asset_, amount_)));
    }

    function _supplyData(address asset_, uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(MoonwellSupplyFuse.enter, (MoonwellSupplyFuseEnterData(asset_, amount_, 0)));
    }

    function _withdrawData(address asset_, uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(MoonwellSupplyFuse.exit, (MoonwellSupplyFuseExitData(asset_, amount_)));
    }

    function testBorrowWithoutCollateralOrAboveLimitReverts() public {
        // no collateral at all
        _expectExecRevertText("math error", address(borrowFuse), _borrowData(C.USDT, 1_000e18));

        // collateral supplied but not enabled
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "deposit is not enabled");
        _expectExecRevertText("math error", address(borrowFuse), _borrowData(C.USDT, 1_000e18));

        // enabled, but the borrow is worth the whole collateral, above any collateral factor below 100%
        _enable(C.V_BTC);
        uint256 aboveLimit = (OPEN_COLLATERAL_BTCB * _price(C.BTCB)) / _price(C.USDT);
        _expectExecRevertText("math error", address(borrowFuse), _borrowData(C.USDT, aboveLimit));

        assertEq(_debt(C.V_USDT), 0, "no debt after the refused borrows");
        _assertNavMatchesVenus("after refused borrows");
    }

    function testWithdrawalOfCollateralSecuringDebtReverts() public {
        _openBtcbUsdtPosition();
        uint256 suppliedBefore = _supplied(C.V_BTC);

        _expectExecRevertText("math error", address(supplyFuse), _withdrawData(C.BTCB, type(uint256).max));

        assertEq(_supplied(C.V_BTC), suppliedBefore, "collateral untouched");
        assertEq(_debt(C.V_USDT), OPEN_BORROW_USDT, "debt untouched");
        _assertNavMatchesVenus("after refused withdrawal");
    }

    function testSupplyCapReverts() public {
        IVenusVToken(C.V_USDT).accrueInterest();
        uint256 supplied = (IVenusVToken(C.V_USDT).totalSupply() * IVenusVToken(C.V_USDT).exchangeRateStored()) / 1e18;

        _setSupplyCap(C.V_USDT, supplied + 1_000e18);
        _expectExecRevertText("market supply cap reached", address(supplyFuse), _supplyData(C.USDT, 5_000e18));

        _setSupplyCap(C.V_USDT, 0);
        _expectExecRevertText("market supply cap is 0", address(supplyFuse), _supplyData(C.USDT, 5_000e18));

        assertEq(_supplied(C.V_USDT), 0, "nothing supplied");
        _assertNavMatchesVenus("after refused supplies");
    }

    function testBorrowCapReverts() public {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _enable(C.V_BTC);

        IVenusVToken(C.V_USDT).accrueInterest();
        _setBorrowCap(C.V_USDT, IVenusVToken(C.V_USDT).totalBorrows() + 1_000e18);
        _expectExecRevertText("market borrow cap reached", address(borrowFuse), _borrowData(C.USDT, 5_000e18));

        assertEq(_debt(C.V_USDT), 0, "no debt after the refused borrow");
        _assertNavMatchesVenus("after refused borrow");
    }

    function testPausedActionsRevertAndReadsKeepWorking() public {
        _openBtcbUsdtPosition();
        _supply(C.USDT, 5_000e18);

        _pauseAction(C.V_USDT, ACTION_MINT);
        _expectExecRevertText("action is paused", address(supplyFuse), _supplyData(C.USDT, 1_000e18));

        _pauseAction(C.V_USDT, ACTION_REDEEM);
        _expectExecRevertText("action is paused", address(supplyFuse), _withdrawData(C.USDT, 1_000e18));

        _pauseAction(C.V_USDT, ACTION_BORROW);
        _expectExecRevertText("action is paused", address(borrowFuse), _borrowData(C.USDT, 1_000e18));

        _pauseAction(C.V_USDT, ACTION_REPAY);
        _expectExecRevertText("action is paused", address(borrowFuse), _repayData(C.USDT, 1_000e18));

        assertEq(_debt(C.V_USDT), OPEN_BORROW_USDT, "debt untouched");
        // the market refresh only reads Venus, so it keeps working and matches Venus
        _refresh();
        _assertNavMatchesVenus("paused market refresh");
    }

    function testAlphaExitAboveMarketCashReverts() public {
        _supply(C.USDT, 50_000e18);
        _drainCash(C.V_USDT, 5_000e18);
        IVenusVToken(C.V_USDT).accrueInterest();
        uint256 cash = IVenusVToken(C.V_USDT).getCash();

        // twin inside the cash passes
        uint256 inside = cash / 2;
        uint256 idleBefore = IERC20(C.USDT).balanceOf(address(vault));
        _withdraw(C.USDT, inside);
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore + inside, "withdrawal inside the cash paid");
        _assertNavMatchesVenus("withdrawal inside the cash");

        // above the cash: Venus refuses and the Alpha exit is not clamped
        uint256 remaining = _supplied(C.V_USDT);
        assertGt(remaining, IVenusVToken(C.V_USDT).getCash(), "position is larger than the cash");
        _expectExecRevertText("math error", address(supplyFuse), _withdrawData(C.USDT, remaining));
        assertEq(_supplied(C.V_USDT), remaining, "position untouched");
    }
}
