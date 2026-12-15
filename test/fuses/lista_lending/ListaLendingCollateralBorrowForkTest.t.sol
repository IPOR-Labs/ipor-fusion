// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Position, MarketParams, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {IMoolah} from "../../../contracts/fuses/lista_lending/ext/IMoolah.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingCollateralBorrowForkTest
/// @notice IL-9834 T14 (K3, K5): collateral, borrow and repay on an 18-decimal collateral market (BTCB -> USD1) and on
///         a 6-decimal collateral market (XAUt -> USD1), repay by amount and by shares, collateral withdrawal, NAV
///         after every step and no allowance left. Fork block offset 5, no `vm.warp`.
contract ListaLendingCollateralBorrowForkTest is ListaLendingForkTestBase {
    uint256 internal constant BORROW = 20_000e18;
    uint256 internal constant LIQUIDITY = 50_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 5;
    }

    // ---
    // BTCB (18 decimals)
    // ---

    /// @dev K3: BTCB collateral, borrow, partial repay by amount, full repay by amount, collateral withdrawal.
    function testShouldBorrowAndRepayByAmountOnBtcbMarket() external {
        _scenarioByAmount(A.ID_BTCB_USD1, A.BTCB);
    }

    /// @dev K3: BTCB collateral, borrow, partial repay by shares, full repay by shares, collateral withdrawal.
    function testShouldBorrowAndRepayBySharesOnBtcbMarket() external {
        _scenarioByShares(A.ID_BTCB_USD1, A.BTCB);
    }

    // ---
    // XAUt (6 decimals)
    // ---

    /// @dev K5: the same by-amount scenario with a 6-decimal collateral token.
    function testShouldBorrowAndRepayByAmountOnXautMarket() external {
        assertEq(IERC20Metadata(A.XAUT).decimals(), 6, "XAUt has 6 decimals");
        _scenarioByAmount(A.ID_XAUT_USD1, A.XAUT);
    }

    /// @dev K5: the same by-shares scenario with a 6-decimal collateral token.
    function testShouldBorrowAndRepayBySharesOnXautMarket() external {
        assertEq(IERC20Metadata(A.XAUT).decimals(), 6, "XAUt has 6 decimals");
        _scenarioByShares(A.ID_XAUT_USD1, A.XAUT);
    }

    /// @dev Twin of the collateral withdrawal: while the debt stands, withdrawing all collateral is refused by the
    ///      core, after the debt is repaid the same action passes.
    function testShouldRefuseCollateralWithdrawalWithDebtAndAllowAfterRepay() external {
        bytes32 market = A.ID_XAUT_USD1;
        uint256 collateral = _open(market, A.XAUT);

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "insufficient collateral"));
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, collateral, "refused withdrawal leaves the collateral");

        _execute(_actRepay(market, type(uint256).max));
        _assertAllowanceZero(A.USD1);
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "collateral withdrawn after repay");
        assertEq(IERC20(A.XAUT).balanceOf(address(vault)), collateral, "collateral back in the vault");
        _assertAllowanceZero(A.XAUT);
    }

    // ---
    // early returns of the collateral fuse
    // ---

    /// @dev `ListaLendingCollateralFuse.sol` `enter`, clamp `transferAmount = balance`: the vault holds `c` and asks
    ///      for `2c`: the event, the Moolah position and the vault balance all show `c`, no allowance is left.
    ///      Twin: asking for exactly `c` gives the same result (no clamp needed).
    function testShouldClampCollateralEnterToTheVaultBalance() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 collateral = _collateralFor(market, A.BTCB, BORROW);
        _fund(A.BTCB, address(vault), collateral);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            A.BTCB,
            market,
            collateral
        );
        _execute(_actDepositCollateral(market, collateral * 2));

        assertEq(_position(market).collateral, collateral, "only the balance was supplied");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), 0, "balance taken");
        _assertAllowanceZero(A.BTCB);
        _assertNav("after clamped enter");

        // twin: exact amount
        _fund(A.BTCB, address(vault), collateral);
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            A.BTCB,
            market,
            collateral
        );
        _execute(_actDepositCollateral(market, collateral));
        assertEq(_position(market).collateral, collateral * 2, "twin: exact amount supplied");
    }

    /// @dev `enter`, `transferAmount == 0` early return: the vault holds none of the collateral token; no Moolah
    ///      `supplyCollateral`, no fuse event, no revert. Twin: with a balance the same action emits.
    function testShouldDoNothingOnCollateralEnterWithZeroBalance() external {
        bytes32 market = A.ID_BTCB_USD1;
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), 0, "precondition: no BTCB");

        vm.recordLogs();
        _execute(_actDepositCollateral(market, 1e18));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
        assertEq(_countLogs(logs, address(vault), _enterTopic()), 0, "no fuse enter event");
        assertEq(_position(market).collateral, 0, "no collateral");
        _assertAllowanceZero(A.BTCB);

        _fund(A.BTCB, address(vault), 1e18);
        vm.recordLogs();
        _execute(_actDepositCollateral(market, 1e18));
        logs = vm.getRecordedLogs();
        assertGt(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "twin: Moolah is called");
        assertEq(_countLogs(logs, address(vault), _enterTopic()), 1, "twin: one enter event");
        assertEq(_position(market).collateral, 1e18, "twin: collateral supplied");
    }

    /// @dev `exit`, `withdrawAmount == 0` early return: the position holds no collateral; no Moolah
    ///      `withdrawCollateral`, no fuse event, no revert. Twin: with collateral the same action emits.
    function testShouldDoNothingOnCollateralExitWithoutCollateral() external {
        bytes32 market = A.ID_BTCB_USD1;
        assertEq(_position(market).collateral, 0, "precondition: no collateral");

        vm.recordLogs();
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 0, "no fuse exit event");
        _assertAllowanceZero(A.BTCB);

        _fund(A.BTCB, address(vault), 1e18);
        _execute(_actDepositCollateral(market, 1e18));
        vm.recordLogs();
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        logs = vm.getRecordedLogs();
        assertGt(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "twin: Moolah is called");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 1, "twin: one exit event");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), 1e18, "twin: collateral back");
    }

    /// @dev The zero returns come before the provider read: on the slisBNB -> WBNB market, where Moolah registers a
    ///      provider and the provider word is NOT granted, a zero-balance enter and a no-collateral exit return
    ///      without `UnsupportedProvider` (moving `_grantedProvider` above the trim would revert them). Twin: with
    ///      a balance the same enter reverts with `UnsupportedProvider`.
    function testShouldReturnBeforeProviderReadWhenNothingToMove() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        bytes32[] memory words = new bytes32[](2);
        words[0] = market;
        words[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        _grantMarket65(words);
        address provider = IMoolah(A.MOOLAH).providers(Id.wrap(market), A.SLISBNB);
        assertTrue(provider != address(0), "precondition: Moolah registers a provider for slisBNB");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), 0, "precondition: no slisBNB");

        vm.recordLogs();
        _execute(_two(_actDepositCollateral(market, 1e18), _actWithdrawCollateral(market, type(uint256).max)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
        assertEq(_countLogs(logs, address(vault), _enterTopic()), 0, "no enter event");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 0, "no exit event");

        _fund(A.SLISBNB, address(vault), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                provider
            )
        );
        _execute(_actDepositCollateral(market, 1e18));
    }

    // ---
    // SCENARIOS
    // ---

    function _scenarioByAmount(bytes32 market, address collateralToken) private {
        uint256 collateral = _open(market, collateralToken);
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        // partial repay by amount, the rest stays above the minimum loan
        Position memory before = _position(market);
        uint256 half = BORROW / 2;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market, 0, 0);
        _execute(_actRepay(market, half));
        Position memory afterPartial = _position(market);
        assertLt(afterPartial.borrowShares, before.borrowShares, "partial repay by amount lowers the shares");
        assertGt(afterPartial.borrowShares, 0, "partial repay leaves debt");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - half, "idle USD1 after partial repay");
        _assertAllowanceZero(A.USD1);
        _assertNav("after partial repay by amount");

        // full repay: assets equal to the current debt repays by shares and leaves no dust
        uint256 debt = _assetsOf(market).borrowAssets;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market, 0, 0);
        _execute(_actRepay(market, debt));
        assertEq(_position(market).borrowShares, 0, "full repay by amount clears the debt");
        _assertAllowanceZero(A.USD1);
        _assertNav("after full repay by amount");

        _withdrawCollateralAndCheck(market, collateralToken, collateral);
    }

    function _scenarioByShares(bytes32 market, address collateralToken) private {
        uint256 collateral = _open(market, collateralToken);

        // partial repay by shares: exactly half of the borrow shares
        uint256 shares = _position(market).borrowShares;
        uint256 halfShares = shares / 2;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market, 0, 0);
        _execute(_actRepayShares(market, halfShares));
        assertEq(_position(market).borrowShares, shares - halfShares, "exactly the requested shares were repaid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after partial repay by shares");

        // the rest by shares
        uint256 rest = _position(market).borrowShares;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market, 0, 0);
        _execute(_actRepayShares(market, rest));
        assertEq(_position(market).borrowShares, 0, "repay of all shares clears the debt");
        _assertAllowanceZero(A.USD1);
        _assertNav("after full repay by shares");

        _withdrawCollateralAndCheck(market, collateralToken, collateral);
    }

    /// @dev Supplies liquidity, deposits collateral worth `1 / (3 * lltv)` of the debt capacity, borrows `BORROW` and
    ///      checks events, Moolah position, balances, NAV and allowances. Returns the collateral amount.
    function _open(bytes32 market, address collateralToken) private returns (uint256 collateral) {
        collateral = _collateralFor(market, collateralToken, BORROW);
        _execute(_actSupply(market, LIQUIDITY));
        _fund(collateralToken, address(vault), collateral);
        _refreshAndAssertNav("after funding collateral");

        uint256 usd1Before = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            collateralToken,
            market,
            collateral
        );
        _execute(_actDepositCollateral(market, collateral));
        assertEq(_position(market).collateral, collateral, "collateral in Moolah");
        assertEq(IERC20(collateralToken).balanceOf(address(vault)), 0, "collateral left the vault");
        _assertAllowanceZero(collateralToken);
        _assertNav("after collateral");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), market, 0, 0);
        _execute(_actBorrow(market, BORROW));
        assertGt(_position(market).borrowShares, 0, "borrow shares");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), usd1Before + BORROW, "borrowed USD1 received");
        assertApproxEqAbs(_assetsOf(market).borrowAssets, BORROW, 10, "debt equals the borrowed amount");
        _assertAllowanceZero(A.USD1);
        _assertNav("after borrow");
        // the position is in the NAV: collateral + deposit - debt
        _refreshAndAssertNav("after refresh with debt");
    }

    function _withdrawCollateralAndCheck(bytes32 market, address collateralToken, uint256 collateral) private {
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            collateralToken,
            market,
            collateral
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "collateral must be withdrawn");
        assertEq(IERC20(collateralToken).balanceOf(address(vault)), collateral, "collateral back in the vault");
        _assertAllowanceZero(collateralToken);
        _assertNav("after collateral withdrawal");
    }

    /// @dev Collateral amount (token units) that puts the loan-to-value at a third of the market LLTV, from the
    ///      Lista oracle and the LLTV read on the fork.
    function _collateralFor(bytes32 market, address collateralToken, uint256 borrow) private view returns (uint256) {
        MarketParams memory p = _params(market);
        uint256 debtUsd8 = (borrow * _listaPrice(A.USD1)) / 1e18;
        uint256 neededUsd8 = (debtUsd8 * 3e18) / p.lltv;
        return (neededUsd8 * 10 ** IERC20Metadata(collateralToken).decimals()) / _listaPrice(collateralToken);
    }

    function _enterTopic() private pure returns (bytes32) {
        return ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter.selector;
    }

    function _exitTopic() private pure returns (bytes32) {
        return ListaLendingCollateralFuse.ListaLendingCollateralFuseExit.selector;
    }

    /// @dev Counts the logs of `emitter_`; `topic0_ == 0` counts all of them.
    function _countLogs(Vm.Log[] memory logs_, address emitter_, bytes32 topic0_) private pure returns (uint256 n_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && (topic0_ == bytes32(0) || logs_[i].topics[0] == topic0_)) {
                ++n_;
            }
        }
    }
}
