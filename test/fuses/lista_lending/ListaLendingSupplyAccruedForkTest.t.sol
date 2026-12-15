// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Market} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";

import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingSupplyAccruedForkTest
/// @notice Interest over time on the lender side (IL-9834 T12, K5). Exactly one test because it calls `vm.warp`.
///         Fork block offset 3.
contract ListaLendingSupplyAccruedForkTest is ListaLendingForkTestBase {
    using MorphoBalancesLib for IMorpho;

    address internal constant BORROWER = address(0xB0771);

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 3;
    }

    /// @dev A second account borrows most of the market and time passes. (1) The view value of the vault position
    ///      (interest accrued in memory) equals the value after `accrueInterest` booked the interest. (2) After more
    ///      time with the interest unbooked, withdrawing the whole position is trimmed to the free liquidity from the
    ///      view and Moolah accepts exactly that amount, leaving no liquidity: the accrual of the view equals the
    ///      accrual in `withdraw`.
    function testShouldMatchViewValueAfterAccrueInterestAndWithdrawExactFreeLiquidity() external {
        bytes32 market = A.ID_BTCB_USD1;
        MarketParams memory params = _params(market);
        uint256 supplied = 50_000e18;
        _execute(_actSupply(market, supplied));
        _borrowAsSecondAccount(params, 5_000e18);

        // (1) interest is earned and the view equals the booked value
        _warp(7 days);
        Market memory stale = _moolah().market(_id(market));
        assertLt(stale.lastUpdate, block.timestamp, "precondition: interest is not booked");

        uint256 viewAssets = _assetsOf(market).supplyAssets;
        assertGt(viewAssets, supplied + 1e18, "interest must have accrued on the vault position");

        _moolah().accrueInterest(params);
        assertEq(_moolah().market(_id(market)).lastUpdate, block.timestamp, "interest booked");
        (uint256 totalSupplyAssets, uint256 totalSupplyShares, , ) = _moolah().expectedMarketBalances(params);
        uint256 bookedAssets = (_position(market).supplyShares * (totalSupplyAssets + 1)) / (totalSupplyShares + 1e6);
        assertEq(viewAssets, bookedAssets, "view value must equal the value after accrueInterest");
        _refreshAndAssertNav("after interest booked");

        // (2) more time, interest unbooked again, withdraw exactly the free liquidity
        _warp(3 days);
        assertLt(_moolah().market(_id(market)).lastUpdate, block.timestamp, "precondition: unbooked again");
        (uint256 supplyView, , uint256 borrowView, ) = _moolah().expectedMarketBalances(params);
        uint256 liquidity = supplyView - borrowView;
        assertEq(liquidity, 5_000e18, "interest does not change the free liquidity");
        assertGt(_assetsOf(market).supplyAssets, liquidity, "precondition: the position exceeds the liquidity");
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, liquidity);
        _execute(_actWithdraw(market, type(uint256).max));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + liquidity, "exactly the free liquidity paid");
        (uint256 supplyAfter, , uint256 borrowAfter, ) = _moolah().expectedMarketBalances(params);
        assertEq(supplyAfter, borrowAfter, "no liquidity left, no revert from a 1 wei accrual difference");
        assertGt(_position(market).supplyShares, 0, "the illiquid part stays supplied");
        _assertAllowanceZero(A.USD1);
        _assertNav("after withdrawing the free liquidity");
    }

    /// @dev The second account posts BTCB collateral (about 1.3x the need at the market LLTV) and borrows the
    ///      liquidity of the market down to `leave_` USD1.
    function _borrowAsSecondAccount(MarketParams memory params_, uint256 leave_) private {
        (uint256 supply, , uint256 borrow, ) = _moolah().expectedMarketBalances(params_);
        assertGt(supply - borrow, leave_, "precondition: market liquidity above the amount to leave");
        uint256 borrowAssets = supply - borrow - leave_;
        uint256 collateral = (((borrowAssets * _priceOf(A.USD1)) / _priceOf(A.BTCB)) * 1e18 * 13) / (params_.lltv * 10);

        _fund(A.BTCB, BORROWER, collateral);
        vm.startPrank(BORROWER);
        IERC20(A.BTCB).approve(A.MOOLAH, collateral);
        _moolah().supplyCollateral(params_, collateral, BORROWER, "");
        _moolah().borrow(params_, borrowAssets, 0, BORROWER, BORROWER);
        vm.stopPrank();
    }
}
