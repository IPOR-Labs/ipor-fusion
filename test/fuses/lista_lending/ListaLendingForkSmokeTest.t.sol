// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {ListaLendingFlashLoanFuse} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingForkSmokeTest
/// @notice Smoke test of the fork test base (IL-9834 T10): one short scenario each for supply and withdraw (K2),
///         collateral and borrow (K3) and the flash loan (K4) on the real Moolah. Fork block offset 1, no `vm.warp`.
contract ListaLendingForkSmokeTest is ListaLendingForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 1;
    }

    /// @dev K2: supply and withdraw USD1 on the BTCB -> USD1 and XAUt -> USD1 markets.
    function testShouldSupplyAndWithdrawOnBothPlainMarkets() external {
        uint256 amount = 10_000e18;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        // supply to both markets, every action goes through our fuse (event) and moves the Moolah position
        bytes32[2] memory markets = [A.ID_BTCB_USD1, A.ID_XAUT_USD1];
        for (uint256 i; i < 2; ++i) {
            Position memory before = _position(markets[i]);

            vm.expectEmit(false, false, false, true, address(vault));
            emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, markets[i], amount);
            _execute(_actSupply(markets[i], amount));

            assertGt(_position(markets[i]).supplyShares, before.supplyShares, "supply shares must grow");
            assertApproxEqAbs(_assetsOf(markets[i]).supplyAssets, amount, 10, "supply assets");
            _assertAllowanceZero(A.USD1);
            _assertNav("after supply");
        }
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - 2 * amount, "idle USD1 after supply");

        // partial withdraw on the first market
        Position memory beforePartial = _position(A.ID_BTCB_USD1);
        _execute(_actWithdraw(A.ID_BTCB_USD1, amount / 2));
        assertLt(_position(A.ID_BTCB_USD1).supplyShares, beforePartial.supplyShares, "partial withdraw shares");
        _assertNav("after partial withdraw");

        // full withdraw on both markets leaves no position and no dust
        for (uint256 i; i < 2; ++i) {
            vm.expectEmit(false, false, false, false, address(vault));
            emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, markets[i], 0);
            _execute(_actWithdraw(markets[i], type(uint256).max));
            assertEq(_position(markets[i]).supplyShares, 0, "position must be empty after full withdraw");
            _assertAllowanceZero(A.USD1);
        }
        assertApproxEqAbs(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, 10, "idle USD1 after full withdraw");
        _assertNav("after full withdraw");
    }

    /// @dev K3: BTCB collateral and a USD1 loan against it, repayment by shares, collateral withdrawal.
    function testShouldDepositCollateralBorrowRepayAndWithdrawCollateral() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 borrowAmount = 20_000e18;
        // collateral worth about borrowAmount / 0.3 USD, from the vault middleware price (18 decimals, 18-dec token)
        uint256 collateral = (borrowAmount * 1e18 * 10) / (3 * _priceOf(A.BTCB));

        // liquidity for the borrow comes from the vault's own supply, the position is independent of other suppliers
        _execute(_actSupply(market, 60_000e18));
        _fund(A.BTCB, address(vault), collateral);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            A.BTCB,
            market,
            collateral
        );
        _execute(_actDepositCollateral(market, collateral));
        assertEq(_position(market).collateral, collateral, "collateral in Moolah");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), 0, "collateral left the vault");
        _assertAllowanceZero(A.BTCB);
        _assertNav("after collateral");

        uint256 idleBeforeBorrow = IERC20(A.USD1).balanceOf(address(vault));
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), market, 0, 0);
        _execute(_actBorrow(market, borrowAmount));
        assertGt(_position(market).borrowShares, 0, "borrow shares");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBeforeBorrow + borrowAmount, "borrowed USD1 received");
        _assertNav("after borrow");

        // the debt is at or below the amount: repaying a larger amount clears it by shares
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market, 0, 0);
        _execute(_actRepay(market, borrowAmount + 1e18));
        assertEq(_position(market).borrowShares, 0, "debt must be repaid by shares");
        _assertAllowanceZero(A.USD1);
        _assertNav("after repay");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            A.BTCB,
            market,
            collateral
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "collateral must be withdrawn");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), collateral, "collateral back in the vault");
        _assertNav("after collateral withdrawal");
    }

    /// @dev K4: a flash loan of USD1 whose callback supplies the whole amount to a market; Moolah pulls the exact
    ///      amount back from the idle USD1 of the vault and no allowance is left.
    function testShouldRunFlashLoanWithSupplyInCallback() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 amount = 1_000e18;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        uint256 navBefore = _navVault();

        FuseAction[] memory callback = _one(_actSupply(market, amount));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, callback));

        assertApproxEqAbs(_assetsOf(market).supplyAssets, amount, 10, "callback supply reached Moolah");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - amount, "flash amount repaid from idle USD1");
        _assertAllowanceZero(A.USD1);
        _assertNav("after flash loan");
        assertApproxEqRel(_navVault(), navBefore, NAV_TOLERANCE_REL, "flash loan has no fee, NAV unchanged");
    }
}
