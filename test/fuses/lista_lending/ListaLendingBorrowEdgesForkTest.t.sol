// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Position, MarketParams, Market} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {ListaLendingNavCalculator} from "./ListaLendingNavCalculator.sol";
import {IMoolahTest} from "./ListaLendingTestInterfaces.sol";

/// @dev Shared position setup of the borrow edge suites: liquidity, BTCB collateral at a third of the LLTV, a USD1 loan.
abstract contract ListaLendingBorrowEdgesBase is ListaLendingForkTestBase {
    uint256 internal constant BORROW = 20_000e18;
    bytes32 internal constant MARKET = A.ID_BTCB_USD1;

    function _openPosition() internal returns (uint256 collateral) {
        MarketParams memory p = _params(MARKET);
        uint256 debtUsd8 = (BORROW * _listaPrice(A.USD1)) / 1e18;
        uint256 neededUsd8 = (debtUsd8 * 3e18) / p.lltv;
        collateral = (neededUsd8 * 10 ** IERC20Metadata(A.BTCB).decimals()) / _listaPrice(A.BTCB);

        _execute(_actSupply(MARKET, 50_000e18));
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actDepositCollateral(MARKET, collateral));
        _execute(_actBorrow(MARKET, BORROW));
        assertGt(_position(MARKET).borrowShares, 0, "setup: debt exists");
    }

    function _minLoan() internal view returns (uint256) {
        return IMoolahTest(A.MOOLAH).minLoan(_params(MARKET));
    }

    function _remainTooLow() internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", "remain borrow too low");
    }
}

/// @title ListaLendingBorrowEdgesForkTest
/// @notice IL-9834 T14 (DA-03): edges of the repay and borrow inputs on the real Moolah. Fork block offset 6, no
///         `vm.warp`: the debt equals the borrowed amount (rounded up) because no time passes.
contract ListaLendingBorrowEdgesForkTest is ListaLendingBorrowEdgesBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 6;
    }

    /// @dev `assets` equal to the debt repays the whole debt by shares.
    function testShouldRepayWholeDebtByShares_WhenAssetsEqualDebt() external {
        _openPosition();
        uint256 debt = _assetsOf(MARKET).borrowAssets;

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, debt));

        assertEq(_position(MARKET).borrowShares, 0, "assets == debt clears the debt");
        _assertAllowanceZero(A.USD1);
        _assertNav("after repay at debt");
    }

    /// @dev `assets` above the debt repays only the debt, no dust and no overpayment.
    function testShouldRepayWholeDebtByShares_WhenAssetsAboveDebt() external {
        _openPosition();
        uint256 debt = _assetsOf(MARKET).borrowAssets;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, debt + 1_000e18));

        assertEq(_position(MARKET).borrowShares, 0, "assets > debt clears the debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - debt, "exactly the debt was paid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after repay above debt");
    }

    /// @dev `assets` = debt - 1 would leave 1 wei of debt: Moolah refuses with its minimum loan error. The twin
    ///      (`assets` = debt) is the test above.
    function testShouldRevert_WhenRepayAssetsLeaveDebtBelowMinLoan() external {
        _openPosition();
        uint256 debt = _assetsOf(MARKET).borrowAssets;
        assertGt(_minLoan(), 1, "minimum loan is set");
        Position memory before = _position(MARKET);

        vm.expectRevert(_remainTooLow());
        _execute(_actRepay(MARKET, debt - 1));

        assertEq(_position(MARKET).borrowShares, before.borrowShares, "refused repay leaves the debt");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev A repay that leaves a debt above the minimum loan passes (twin of the refusal above).
    function testShouldRepayPartially_WhenRemainingDebtAboveMinLoan() external {
        _openPosition();
        uint256 debt = _assetsOf(MARKET).borrowAssets;
        uint256 repayAmount = debt - 2 * _minLoan();
        Position memory before = _position(MARKET);

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, repayAmount));

        assertLt(_position(MARKET).borrowShares, before.borrowShares, "debt went down");
        assertGt(_position(MARKET).borrowShares, 0, "debt remains");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Shares above the position are trimmed to the position, the whole debt is repaid.
    function testShouldTrimRepayShares_WhenSharesAbovePosition() external {
        _openPosition();
        uint256 shares = _position(MARKET).borrowShares;
        uint256 debt = _assetsOf(MARKET).borrowAssets;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepayShares(MARKET, shares * 10));

        assertEq(_position(MARKET).borrowShares, 0, "trimmed shares clear the debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - debt, "paid exactly the debt");
        _assertAllowanceZero(A.USD1);
        _assertNav("after trimmed repay");
    }

    /// @dev Shares take precedence over assets when both are given.
    function testShouldPreferShares_WhenSharesAndAssetsGiven() external {
        _openPosition();
        uint256 shares = _position(MARKET).borrowShares;
        uint256 quarter = shares / 4;

        _execute(_actRepayIn(MARKET, type(uint256).max, quarter));

        assertEq(_position(MARKET).borrowShares, shares - quarter, "only the shares were repaid");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Borrow by shares mints exactly the requested shares.
    function testShouldBorrowByShares() external {
        MarketParams memory p = _params(MARKET);
        uint256 collateral = _collateralForBorrow(p);
        _execute(_actSupply(MARKET, 50_000e18));
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actDepositCollateral(MARKET, collateral));
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        // convert the wanted assets to shares with the market totals (virtual shares of the Morpho share math)
        Market memory m = _moolah().market(_id(MARKET));
        uint256 shares = (uint256(BORROW) * (uint256(m.totalBorrowShares) + 1e6)) / (uint256(m.totalBorrowAssets) + 1);

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), MARKET, 0, 0);
        _execute(_actBorrowShares(MARKET, shares));

        assertEq(_position(MARKET).borrowShares, shares, "exactly the requested shares were minted");
        assertGt(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "USD1 received");
        _assertAllowanceZero(A.USD1);
        _assertNav("after borrow by shares");
    }

    /// @dev Assets and shares together make Moolah refuse with its input check; the same assets alone pass.
    function testShouldRevertWithInconsistentInput_WhenBorrowAssetsAndSharesBothGiven_ThenBorrowWithAssetsOnly()
        external
    {
        MarketParams memory p = _params(MARKET);
        uint256 collateral = _collateralForBorrow(p);
        _execute(_actSupply(MARKET, 50_000e18));
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actDepositCollateral(MARKET, collateral));
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "inconsistent input"));
        _execute(_actBorrowIn(MARKET, 1_000e18, 1e6));
        assertEq(_position(MARKET).borrowShares, 0, "refused borrow creates no debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "nothing was received");
        _assertAllowanceZero(A.USD1);

        // twin: the same assets with zero shares are borrowed
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), MARKET, 0, 0);
        _execute(_actBorrowIn(MARKET, 1_000e18, 0));

        assertGt(_position(MARKET).borrowShares, 0, "assets-only borrow creates debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + 1_000e18, "received exactly the assets");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Zero assets and zero shares make no call: no event from the fuse, no change in Moolah.
    function testShouldDoNothing_WhenBorrowAndRepayInputsAreZero() external {
        _openPosition();
        Position memory before = _position(MARKET);
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _execute(_actBorrowIn(MARKET, 0, 0));
        _execute(_actRepayIn(MARKET, 0, 0));

        assertEq(_countFuseEvents(), 0, "no borrow or repay event for zero inputs");
        Position memory afterZero = _position(MARKET);
        assertEq(afterZero.borrowShares, before.borrowShares, "borrow shares unchanged");
        assertEq(afterZero.collateral, before.collateral, "collateral unchanged");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev A repay without debt makes no call to Moolah and emits nothing; the twin with debt emits the event.
    function testShouldDoNothing_WhenRepayWithoutDebt() external {
        uint256 collateral = _collateralForBorrow(_params(MARKET));
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actDepositCollateral(MARKET, collateral));
        assertEq(_position(MARKET).borrowShares, 0, "no debt");
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _execute(_actRepay(MARKET, 1_000e18));
        _execute(_actRepayShares(MARKET, 1_000e18));

        assertEq(_countFuseEvents(), 0, "no repay event without debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        _assertAllowanceZero(A.USD1);
    }

    function _collateralForBorrow(MarketParams memory p) private view returns (uint256) {
        uint256 debtUsd8 = (BORROW * _listaPrice(A.USD1)) / 1e18;
        uint256 neededUsd8 = (debtUsd8 * 3e18) / p.lltv;
        return (neededUsd8 * 10 ** IERC20Metadata(A.BTCB).decimals()) / _listaPrice(A.BTCB);
    }

    /// @dev Counts the recorded logs of the borrow fuse events emitted from the vault.
    function _countFuseEvents() private returns (uint256 count_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) &&
                (logs[i].topics[0] == ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter.selector ||
                    logs[i].topics[0] == ListaLendingBorrowFuse.ListaLendingBorrowFuseExit.selector)
            ) {
                ++count_;
            }
        }
    }
}

/// @title ListaLendingBorrowInterestForkTest
/// @notice IL-9834 T14 (DA-03, point 3 of the Codex review): repay edges with accrued interest. Fork block offset 24,
///         ONE test because it uses `vm.warp`.
contract ListaLendingBorrowInterestForkTest is ListaLendingBorrowEdgesBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 24;
    }

    /// @dev After a day the debt is the principal plus interest. Repaying the old principal leaves only the interest,
    ///      below the minimum loan: Moolah refuses. Repaying the current debt (calculator) clears the shares and
    ///      leaves no allowance.
    function testShouldHandleRepayEdgesWithAccruedInterest() external {
        _openPosition();
        Position memory opened = _position(MARKET);
        uint256 principal = _assetsOf(MARKET).borrowAssets;

        uint256 minLoan = _minLoan();
        uint256 usd1Price = _listaPrice(A.USD1);
        uint256 btcbPrice = _listaPrice(A.BTCB);

        _warp(1 days);
        // the Lista oracle refuses a price older than its configured tolerance (see the README): pin its views to the
        // values read before the warp, so that only time (interest) changes; the middleware prices of the vault are
        // Chainlink and still fresh
        _mockListaPrice(A.USD1, usd1Price);
        _mockListaPrice(A.BTCB, btcbPrice);

        uint256 debt = _assetsOf(MARKET).borrowAssets;
        uint256 interest = debt - principal;
        assertGt(interest, 0, "interest accrued");
        assertLt(interest, minLoan, "interest alone is below the minimum loan");
        assertGt(debt, BORROW, "debt grew above the principal");

        _assertMarket65ValuationAccruesInterest();

        // assets = the old principal would leave only the interest
        vm.expectRevert(_remainTooLow());
        _execute(_actRepay(MARKET, principal));
        assertEq(_position(MARKET).borrowShares, opened.borrowShares, "refused repay leaves the shares");
        _assertAllowanceZero(A.USD1);

        // twin: assets = the current debt repays everything by shares
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, debt));

        assertEq(_position(MARKET).borrowShares, 0, "debt shares are zero after repaying the current debt");
        assertLe(idleBefore - IERC20(A.USD1).balanceOf(address(vault)), debt, "paid at most the computed debt");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev C-013: the vault has an open debt with interest that Moolah has not booked yet. The refreshed market 65
    ///      value equals the independent calculator (deposit + collateral - debt, with accrued interest) and differs
    ///      from the value on the stored (stale) totals by the unbooked interest (the direction is not asserted: the
    ///      vault accrues interest on both its supply and its debt in this market).
    function _assertMarket65ValuationAccruesInterest() private {
        uint256 tolerance = 100;
        Market memory stored = _moolah().market(_id(MARKET));
        assertLt(stored.lastUpdate, block.timestamp, "interest is not booked yet");
        Position memory pos = _position(MARKET);

        _refreshMarkets();
        uint256 cached = vault.totalAssetsInMarket(LISTA_LENDING_MARKET_ID);

        // independent calculator: every granted market, floored at zero, converted with the middleware USD1 price
        uint256 usd;
        bytes32[] memory ids = _grantedMarketIds();
        for (uint256 i; i < ids.length; ++i) {
            int256 value = _marketValueUsd(ids[i]);
            if (value > 0) {
                usd += uint256(value);
            }
        }
        uint256 calculated = (usd * 1e18) / _priceOf(A.USD1);
        assertApproxEqAbs(cached, calculated, tolerance, "market 65 equals the calculator with accrued interest");

        // value on the stale totals: same shares, no accrual (deposit rounded down, debt rounded up)
        uint256 staleDebt = _toAssetsUp(pos.borrowShares, stored.totalBorrowAssets, stored.totalBorrowShares);
        uint256 staleSupply = _toAssetsDown(pos.supplyShares, stored.totalSupplyAssets, stored.totalSupplyShares);
        ListaLendingNavCalculator.Assets memory fresh = _assetsOf(MARKET);
        assertGt(fresh.borrowAssets, staleDebt, "accrued debt is above the debt on the stale totals");

        // stale value = fresh value + (fresh debt - stale debt) - (fresh supply - stale supply), all in USD1
        uint256 staleValue = calculated + (fresh.borrowAssets - staleDebt) - (fresh.supplyAssets - staleSupply);
        assertGe(
            calculated > staleValue ? calculated - staleValue : staleValue - calculated,
            100 * tolerance,
            "the refreshed value differs from the stale one by far more than the tolerance"
        );
    }

    function _toAssetsUp(uint256 shares_, uint256 totalAssets_, uint256 totalShares_) private pure returns (uint256) {
        return (shares_ * (totalAssets_ + 1) + (totalShares_ + 1e6) - 1) / (totalShares_ + 1e6);
    }

    function _toAssetsDown(uint256 shares_, uint256 totalAssets_, uint256 totalShares_) private pure returns (uint256) {
        return (shares_ * (totalAssets_ + 1)) / (totalShares_ + 1e6);
    }
}
