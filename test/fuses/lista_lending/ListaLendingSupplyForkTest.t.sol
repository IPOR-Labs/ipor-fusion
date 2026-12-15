// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";

import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {IMoolahTest} from "./ListaLendingTestInterfaces.sol";

/// @title ListaLendingSupplyForkTest
/// @notice Lender side of the Lista Lending supply fuse on the live Moolah (IL-9834 T12, K2 and K5): supply and
///         withdraw USD1 on the BTCB -> USD1 and XAUt -> USD1 markets, NAV after each step, full exit without dust,
///         an amount above the position, a withdrawal trimmed to the free liquidity after a second account borrowed
///         the rest, and zero amounts. Fork block offset 2, no `vm.warp`.
contract ListaLendingSupplyForkTest is ListaLendingForkTestBase {
    using MorphoBalancesLib for IMorpho;

    address internal constant BORROWER = address(0xB0770);

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 2;
    }

    // ---
    // supply and withdraw (K2, K5)
    // ---

    /// @dev Supply, partial withdraw and full exit on both plain markets; each action goes through our fuse (event)
    ///      and changes the Moolah position, no allowance is left and NAV matches the independent calculation.
    function testShouldSupplyAndWithdrawUsd1OnBothPlainMarkets() external {
        bytes32[2] memory markets = [A.ID_BTCB_USD1, A.ID_XAUT_USD1];
        uint256 amount = 10_000e18;
        uint256 idleStart = IERC20(A.USD1).balanceOf(address(vault));

        for (uint256 i; i < 2; ++i) {
            bytes32 market = markets[i];
            Position memory p0 = _position(market);

            vm.expectEmit(false, false, false, true, address(vault));
            emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, market, amount);
            _execute(_actSupply(market, amount));

            assertGt(_position(market).supplyShares, p0.supplyShares, "supply shares must grow");
            assertApproxEqAbs(_assetsOf(market).supplyAssets, amount, 10, "assets");
            _assertAllowanceZero(A.USD1);
            _assertNav("after supply");

            uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
            uint256 sharesBefore = _position(market).supplyShares;
            vm.expectEmit(false, false, false, true, address(vault));
            emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, 4_000e18);
            _execute(_actWithdraw(market, 4_000e18));

            assertLt(_position(market).supplyShares, sharesBefore, "partial withdraw must burn shares");
            assertGt(_position(market).supplyShares, 0, "partial withdraw must keep a position");
            assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + 4_000e18, "idle after partial withdraw");
            assertApproxEqAbs(_assetsOf(market).supplyAssets, 6_000e18, 10, "assets after partial withdraw");
            _assertAllowanceZero(A.USD1);
            _assertNav("after partial withdraw");
        }

        for (uint256 i; i < 2; ++i) {
            vm.expectEmit(false, false, false, false, address(vault));
            emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, markets[i], 0);
            _execute(_actWithdraw(markets[i], type(uint256).max));
            assertEq(_position(markets[i]).supplyShares, 0, "full exit must leave no position");
            _assertAllowanceZero(A.USD1);
            _assertNav("after full exit");
        }
        assertApproxEqAbs(IERC20(A.USD1).balanceOf(address(vault)), idleStart, 20, "all USD1 back in the vault");
    }

    // ---
    // full exit without dust
    // ---

    function testShouldClearTheWholePositionOnFullExitBtcbMarket() external {
        _assertFullExitLeavesNoDust(A.ID_BTCB_USD1);
    }

    function testShouldClearTheWholePositionOnFullExitXautMarket() external {
        _assertFullExitLeavesNoDust(A.ID_XAUT_USD1);
    }

    /// @dev Withdrawing everything but a few wei by assets keeps a position (twin), a second withdrawal of exactly
    ///      the view value of the position covers the whole position and exits by shares: no dust.
    function _assertFullExitLeavesNoDust(bytes32 market_) internal {
        _execute(_actSupply(market_, 12_345_678_901_234_567_891_011));
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        uint256 assets = _assetsOf(market_).supplyAssets;

        // twin: strictly below the position the withdrawal goes by assets and the rest stays supplied
        _execute(_actWithdraw(market_, assets - 1_000));
        assertGt(_position(market_).supplyShares, 0, "a withdrawal below the position must keep shares");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + assets - 1_000, "idle after near-full exit");
        // the remainder is a dust position far below the lender minimum: the withdrawal passed anyway (C-014)
        uint256 remainder = _assetsOf(market_).supplyAssets;
        assertGt(remainder, 0, "a remainder is left");
        assertLt(remainder, IMoolahTest(A.MOOLAH).minLoan(_params(market_)), "the remainder is below minLoan");

        // exactly the view value of what is left covers the whole position
        uint256 left = _assetsOf(market_).supplyAssets;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market_, 0);
        _execute(_actWithdraw(market_, left));
        assertEq(_position(market_).supplyShares, 0, "withdrawing the whole view value must leave no shares");
        assertEq(_assetsOf(market_).supplyAssets, 0, "no supply assets left");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + assets - 1_000 + left, "idle after exit");
        _assertAllowanceZero(A.USD1);
        _assertNav("after full exit");
    }

    // ---
    // remainder below minLoan (C-014)
    // ---

    /// @dev Moolah checks the lender minimum only on supply, never on withdraw: a withdrawal that leaves 5 USD1 (below
    ///      minLoan) passes through our fuse. The next supply must lift the WHOLE position to minLoan: a top-up that
    ///      keeps the position below it is refused with `remain supply too low`, a top-up that is itself below minLoan
    ///      but lifts the position to at least minLoan passes (Moolah checks the position, not the single deposit).
    function testShouldWithdrawLeavingRemainderBelowMinLoan_ThenRequireNextSupplyToReachMinLoan() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 minLoan = IMoolahTest(A.MOOLAH).minLoan(_params(market));
        assertGt(minLoan, 6e18, "precondition: minLoan must exceed the remainder plus the small top-up");

        _execute(_actSupply(market, 50e18));
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, 45e18);
        _execute(_actWithdraw(market, 45e18));

        uint256 remainder = _assetsOf(market).supplyAssets;
        assertGt(remainder, 0, "a remainder is left");
        assertLt(remainder, minLoan, "the remainder is below minLoan");
        assertApproxEqAbs(remainder, 5e18, 100, "remainder is about 5 USD1");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + 45e18, "idle after withdraw");
        _assertAllowanceZero(A.USD1);
        _assertNav("after withdraw below minLoan");

        // a small top-up leaves the position below minLoan: Lista refuses and the position is unchanged
        uint256 sharesBefore = _position(market).supplyShares;
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "remain supply too low"));
        _execute(_actSupply(market, 1e18));
        assertEq(_position(market).supplyShares, sharesBefore, "refused top-up leaves the position unchanged");

        // twin: a top-up below minLoan that lifts the whole position to minLoan passes
        uint256 topUp = minLoan - remainder + 1e18;
        assertLt(topUp, minLoan, "precondition: the top-up alone is below minLoan");
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, market, topUp);
        _execute(_actSupply(market, topUp));

        assertGe(_assetsOf(market).supplyAssets, minLoan, "the position reaches minLoan");
        assertGt(_position(market).supplyShares, sharesBefore, "shares grew");
        _assertAllowanceZero(A.USD1);
        _assertNav("after top-up to minLoan");
    }

    // ---
    // amount above the position
    // ---

    /// @dev An amount far above the position is trimmed to the position; the call passes and clears the shares.
    function testShouldTrimAmountAboveThePositionToThePosition() external {
        bytes32 market = A.ID_BTCB_USD1;
        _execute(_actSupply(market, 10_000e18));
        uint256 position = _assetsOf(market).supplyAssets;
        assertGe(_liquidity(market), position, "precondition: the whole position must be liquid");
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, 0);
        _execute(_actWithdraw(market, position + 1_000_000e18));

        assertEq(_position(market).supplyShares, 0, "position cleared");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + position, "only the position is withdrawn");
        _assertAllowanceZero(A.USD1);
        _assertNav("after trimmed exit");
    }

    // ---
    // trimming to the free liquidity
    // ---

    /// @dev A second account borrowed the market down to 10_000 USD1 of liquidity: withdrawing the whole position
    ///      pays exactly the liquidity and keeps the rest supplied. Twin: without the borrow the same call exits
    ///      the whole position (tests above).
    function testShouldTrimWithdrawalToFreeLiquidityWhenSecondAccountBorrowedTheRest() external {
        bytes32 market = A.ID_BTCB_USD1;
        _execute(_actSupply(market, 50_000e18));
        _borrowAsSecondAccount(market, 10_000e18);

        uint256 liquidity = _liquidity(market);
        assertEq(liquidity, 10_000e18, "precondition: liquidity left by the borrower");
        uint256 sharesBefore = _position(market).supplyShares;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, liquidity);
        _execute(_actWithdraw(market, type(uint256).max));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore + liquidity, "exactly the liquidity paid out");
        assertLt(_position(market).supplyShares, sharesBefore, "shares burned");
        assertGt(_position(market).supplyShares, 0, "the part that is not liquid stays supplied");
        assertApproxEqAbs(_assetsOf(market).supplyAssets, 40_000e18, 20, "remaining position");
        assertEq(_liquidity(market), 0, "market liquidity exhausted");
        _assertAllowanceZero(A.USD1);
        _assertNav("after trimmed withdrawal");
    }

    /// @dev With no free liquidity at all the exit is a no-op: no Moolah call, no fuse event, nothing changes.
    function testShouldDoNothingWhenThereIsNoFreeLiquidity() external {
        bytes32 market = A.ID_BTCB_USD1;
        _execute(_actSupply(market, 50_000e18));
        _borrowAsSecondAccount(market, 0);
        assertEq(_liquidity(market), 0, "precondition: no liquidity");

        Position memory before = _position(market);
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _execute(_actWithdraw(market, type(uint256).max));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 0, "no fuse exit event");
        assertEq(_position(market).supplyShares, before.supplyShares, "position unchanged");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        _assertAllowanceZero(A.USD1);
        _assertNav("after no-op exit");
    }

    // ---
    // zero amounts
    // ---

    /// @dev Zero amount: neither supply nor withdraw calls Moolah or emits a fuse event. Twin: the same calls with a
    ///      non-zero amount emit one Moolah event and one fuse event each.
    function testShouldMakeNoCallForZeroAmount() external {
        bytes32 market = A.ID_BTCB_USD1;
        _execute(_actSupply(market, 1_000e18));
        Position memory before = _position(market);
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _execute(_two(_actSupply(market, 0), _actWithdraw(market, 0)));
        Vm.Log[] memory zeroLogs = vm.getRecordedLogs();

        assertEq(_countLogs(zeroLogs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called for zero");
        assertEq(_countLogs(zeroLogs, address(vault), _enterTopic()), 0, "no enter event for zero");
        assertEq(_countLogs(zeroLogs, address(vault), _exitTopic()), 0, "no exit event for zero");
        assertEq(_position(market).supplyShares, before.supplyShares, "position unchanged");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        _assertAllowanceZero(A.USD1);

        vm.recordLogs();
        _execute(_two(_actSupply(market, 1e18), _actWithdraw(market, 1e18)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 2, "Moolah supply and withdraw events");
        assertEq(_countLogs(logs, address(vault), _enterTopic()), 1, "one enter event");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 1, "one exit event");
        _assertAllowanceZero(A.USD1);
        _assertNav("after twin");
    }

    /// @dev `ListaLendingSupplyFuse.sol` `exit`, `shares == 0` early return: on a granted market where the vault has
    ///      no supply the exit returns without a Moolah `withdraw` (an empty `withdraw` would revert on Moolah's
    ///      `inconsistent input`), no fuse event, no revert. Twin: after a supply the same action emits.
    function testShouldDoNothingOnExitWithoutPosition() external {
        bytes32 market = A.ID_BTCB_USD1;
        assertEq(_position(market).supplyShares, 0, "precondition: no supply position");
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _execute(_two(_actWithdraw(market, 1_000e18), _actWithdraw(market, type(uint256).max)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 0, "no fuse exit event");
        assertEq(_position(market).supplyShares, 0, "still no position");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        _assertAllowanceZero(A.USD1);
        _assertNav("after exit without position");

        // twin: with a position the same action calls Moolah once and emits the fuse event
        _execute(_actSupply(market, 1_000e18));
        vm.recordLogs();
        _execute(_actWithdraw(market, 1_000e18));
        logs = vm.getRecordedLogs();
        assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 1, "twin: one Moolah event");
        assertEq(_countLogs(logs, address(vault), _exitTopic()), 1, "twin: one exit event");
    }

    // ---
    // helpers (local)
    // ---

    function _enterTopic() private pure returns (bytes32) {
        return ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter.selector;
    }

    function _exitTopic() private pure returns (bytes32) {
        return ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector;
    }

    /// @dev Counts the logs of `emitter_`; `topic0_ == 0` counts all of them.
    function _countLogs(Vm.Log[] memory logs_, address emitter_, bytes32 topic0_) private pure returns (uint256 n_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && (topic0_ == bytes32(0) || logs_[i].topics[0] == topic0_)) {
                ++n_;
            }
        }
    }

    /// @dev Free liquidity of `market_` with interest accrued to now.
    function _liquidity(bytes32 market_) private view returns (uint256) {
        (uint256 supply, , uint256 borrow, ) = _moolah().expectedMarketBalances(_params(market_));
        return supply > borrow ? supply - borrow : 0;
    }

    /// @dev A second account posts BTCB collateral (about 1.3x the need at the market LLTV) and borrows the
    ///      liquidity of `market_` down to `leave_` USD1. Only for the BTCB -> USD1 market.
    function _borrowAsSecondAccount(bytes32 market_, uint256 leave_) private {
        MarketParams memory params = _params(market_);
        uint256 liquidity = _liquidity(market_);
        assertGt(liquidity, leave_, "precondition: market liquidity above the amount to leave");
        uint256 borrowAssets = liquidity - leave_;
        uint256 collateral = (((borrowAssets * _priceOf(A.USD1)) / _priceOf(A.BTCB)) * 1e18 * 13) / (params.lltv * 10);

        _fund(A.BTCB, BORROWER, collateral);
        vm.startPrank(BORROWER);
        IERC20(A.BTCB).approve(A.MOOLAH, collateral);
        _moolah().supplyCollateral(params, collateral, BORROWER, "");
        _moolah().borrow(params, borrowAssets, 0, BORROWER, BORROWER);
        vm.stopPrank();
    }
}
