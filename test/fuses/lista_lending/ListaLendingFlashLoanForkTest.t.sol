// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {CallbackHandlerLib} from "../../../contracts/libraries/CallbackHandlerLib.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {ListaLendingFlashLoanFuse} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";
import {CallbackHandlerMoolah} from "../../../contracts/handlers/callbacks/CallbackHandlerMoolah.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingFlashLoanForkTest
/// @notice Flash loan fuse on the live Moolah (IL-9834 T17, K4 and K7): actions in the callback and repayment from
///         idle USD1, a repayment funded only by a borrow made inside the callback (the vault holds no free USD1), the
///         twin without that borrow (Moolah cannot pull the repayment), no fee (NAV unchanged), a token outside market
///         66, a vault without the registered handler, a token on the Lista flash-loan blacklist, a paused Moolah and
///         a zero amount. Every refusal has a twin that passes. Fork block offset 11, no `vm.warp`.
contract ListaLendingFlashLoanForkTest is ListaLendingForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 11;
    }

    // ---
    // actions in the callback, repayment from idle USD1
    // ---

    /// @dev Two supplies in the callback (one per market), repaid from the idle USD1 that the vault already holds.
    function testShouldRunSeveralActionsInCallbackAndRepayFromIdle() external {
        uint256 amount = 10_000e18;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        _refreshMarkets();
        uint256 navBefore = _navVault();

        FuseAction[] memory callback = _two(
            _actSupply(A.ID_BTCB_USD1, amount / 2),
            _actSupply(A.ID_XAUT_USD1, amount / 2)
        );

        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, callback));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, address(vault), _supplyTopic()), 2, "one supply event per callback action");
        assertEq(_countLogs(logs, address(vault), _flashTopic()), 1, "one flash loan event");
        assertApproxEqAbs(_assetsOf(A.ID_BTCB_USD1).supplyAssets, amount / 2, 10, "first market supply");
        assertApproxEqAbs(_assetsOf(A.ID_XAUT_USD1).supplyAssets, amount / 2, 10, "second market supply");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore - amount, "repaid from idle USD1, exact amount");
        _assertAllowanceZero(A.USD1);
        _assertNav("after flash loan with two actions");
        assertApproxEqRel(_navVault(), navBefore, NAV_TOLERANCE_REL, "no fee: NAV unchanged");
    }

    // ---
    // repayment funded inside the callback
    // ---

    /// @dev The vault holds no free USD1. The whole flash amount is supplied to the BTCB -> USD1 market, BTCB
    ///      collateral is posted and the same amount is borrowed back; that borrow is the only source of the
    ///      repayment Moolah pulls.
    function testShouldFundRepaymentFromBorrowMadeInCallback() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 amount = 20_000e18;
        uint256 collateral = _prepareNoIdleUsd1(amount);

        uint256 navBefore = _navVault();
        Position memory otherBefore = _position(A.ID_XAUT_USD1);

        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, _fundingCallback(market, amount, collateral)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, address(vault), _supplyTopic()), 1, "supply event");
        assertEq(_countLogs(logs, address(vault), _collateralTopic()), 1, "collateral event");
        assertEq(_countLogs(logs, address(vault), _borrowTopic()), 1, "borrow event");
        assertEq(_countLogs(logs, address(vault), _flashTopic()), 1, "flash loan event");

        Position memory pos = _position(market);
        assertGt(pos.supplyShares, 0, "supply shares");
        assertGt(pos.borrowShares, 0, "borrow shares");
        assertEq(pos.collateral, collateral, "collateral in Moolah");
        assertApproxEqAbs(_assetsOf(market).supplyAssets, amount, 10, "supply assets");
        assertApproxEqAbs(_assetsOf(market).borrowAssets, amount, 10, "borrow assets");
        assertEq(_position(A.ID_XAUT_USD1).supplyShares, otherBefore.supplyShares, "first market untouched");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), 0, "no free USD1 after the repayment");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), 0, "collateral left the vault");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
        _assertNav("after funded flash loan");
        assertApproxEqRel(_navVault(), navBefore, NAV_TOLERANCE_REL, "no fee: NAV unchanged");
    }

    /// @dev Twin: the same flash loan without the borrow. With no free USD1 Moolah cannot pull the repayment and the
    ///      whole execute reverts; nothing stays in Moolah.
    function testShouldRevertWhenRepaymentIsNotFundedInCallback() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 amount = 20_000e18;
        _prepareNoIdleUsd1(amount);

        Position memory before = _position(market);
        uint256 navBefore = _navVault();
        FuseAction[] memory callback = _one(_actSupply(market, amount));

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "transferFrom reverted"));
        _execute(_actFlashLoan(A.USD1, amount, callback));

        Position memory afterPos = _position(market);
        assertEq(afterPos.supplyShares, before.supplyShares, "supply position unchanged");
        assertEq(afterPos.borrowShares, before.borrowShares, "borrow position unchanged");
        assertEq(afterPos.collateral, before.collateral, "collateral unchanged");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), 0, "still no free USD1");
        _assertAllowanceZero(A.USD1);
        assertApproxEqRel(_navVault(), navBefore, NAV_TOLERANCE_REL, "NAV unchanged after the revert");
    }

    // ---
    // token not granted in market 66
    // ---

    /// @dev USDT is not a substrate of market 66: the fuse refuses before any Moolah call.
    function testShouldRevertWhenTokenIsNotGranted() external {
        uint256 amount = 1_000e18;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectRevert(
            abi.encodeWithSelector(ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseUnsupportedToken.selector, A.USDT)
        );
        _execute(_actFlashLoan(A.USDT, amount, new FuseAction[](0)));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "nothing moved");
        _assertAllowanceZero(A.USDT);
        _assertNav("after refused token");
    }

    /// @dev Twin: a granted token (USD1) with an empty callback passes through our fuse.
    function testShouldRunFlashLoanWithGrantedTokenAndEmptyCallback() external {
        uint256 amount = 1_000e18;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, new FuseAction[](0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah was called");
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "borrowed and repaid, balance unchanged");
        _assertAllowanceZero(A.USD1);
        _assertNav("after empty callback");
    }

    // ---
    // no handler
    // ---

    /// @dev Without the registration of (Moolah, onMoolahFlashLoan) the vault fallback has no handler and the callback
    ///      reverts the whole execute with `HandlerNotFound()`. The twin is every other test of this suite.
    function testShouldRevertWithHandlerNotFoundWhenHandlerIsNotRegistered() external {
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).updateCallbackHandler(
            address(0),
            A.MOOLAH,
            CallbackHandlerMoolah.onMoolahFlashLoan.selector
        );

        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        vm.expectRevert(abi.encodeWithSelector(CallbackHandlerLib.HandlerNotFound.selector));
        _execute(_actFlashLoan(A.USD1, 1_000e18, new FuseAction[](0)));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "nothing moved");
        _assertAllowanceZero(A.USD1);

        // registering the handler again restores the flash loan
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).updateCallbackHandler(
            address(callbackHandler),
            A.MOOLAH,
            CallbackHandlerMoolah.onMoolahFlashLoan.selector
        );
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, 1_000e18);
        _execute(_actFlashLoan(A.USD1, 1_000e18, new FuseAction[](0)));
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // Lista blacklist
    // ---

    /// @dev The flash-loan token blacklist of Lista applies even to a token granted in market 66.
    function testShouldRevertWhenTokenIsOnListaBlacklist() external {
        _setFlashLoanTokenBlacklist(A.USD1, true);
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "token blacklisted"));
        _execute(_actFlashLoan(A.USD1, 1_000e18, new FuseAction[](0)));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "nothing moved");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Twin: another token on the blacklist does not matter, and USD1 works again once it is removed.
    function testShouldRunFlashLoanWhenOnlyAnotherTokenIsBlacklistedOrBlacklistIsCleared() external {
        uint256 amount = 1_000e18;
        _setFlashLoanTokenBlacklist(A.BTCB, true);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, new FuseAction[](0)));
        _assertAllowanceZero(A.USD1);

        _setFlashLoanTokenBlacklist(A.USD1, true);
        _setFlashLoanTokenBlacklist(A.USD1, false);
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, new FuseAction[](0)));
        _assertAllowanceZero(A.USD1);
        _assertNav("after blacklist cleared");
    }

    // ---
    // pause
    // ---

    /// @dev `flashLoan` is `whenNotPaused`: while Lista has Moolah paused the revert is `EnforcedPause()`.
    function testShouldRevertWhenMoolahIsPaused() external {
        _pauseMoolah();
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));

        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        _execute(_actFlashLoan(A.USD1, 1_000e18, new FuseAction[](0)));

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "nothing moved");
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Twin: after the unpause the flash loan with a supply in the callback goes through.
    function testShouldRunFlashLoanAfterMoolahIsUnpaused() external {
        uint256 amount = 1_000e18;
        _pauseMoolah();
        _unpauseMoolah();

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, amount);
        _execute(_actFlashLoan(A.USD1, amount, _one(_actSupply(A.ID_BTCB_USD1, amount))));

        assertApproxEqAbs(_assetsOf(A.ID_BTCB_USD1).supplyAssets, amount, 10, "callback supply reached Moolah");
        _assertAllowanceZero(A.USD1);
        _assertNav("after unpause");
    }

    // ---
    // zero amount
    // ---

    /// @dev A zero amount returns early: the fuse event with amount 0, no Moolah call, no allowance, no change, and
    ///      not even the substrate check (USDT is not granted).
    function testShouldDoNothingOnZeroAmount() external {
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        uint256 navBefore = _navVault();
        address[2] memory tokens = [A.USD1, A.USDT];

        for (uint256 i; i < 2; ++i) {
            vm.recordLogs();
            vm.expectEmit(false, false, false, true, address(vault));
            emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), tokens[i], 0);
            _execute(_actFlashLoan(tokens[i], 0, new FuseAction[](0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();

            assertEq(_countLogs(logs, A.MOOLAH, bytes32(0)), 0, "Moolah must not be called");
            assertEq(_countLogs(logs, address(vault), _flashTopic()), 1, "one flash loan event");
            _assertAllowanceZero(tokens[i]);
        }
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleBefore, "idle unchanged");
        assertApproxEqRel(_navVault(), navBefore, NAV_TOLERANCE_REL, "NAV unchanged");
    }

    // ---
    // helpers (local)
    // ---

    /// @dev Moves all idle USD1 into the XAUt market (a plain supply), funds BTCB collateral worth about 3.3 x
    ///      `borrow_` USD and refreshes the markets. Returns the collateral amount.
    function _prepareNoIdleUsd1(uint256 borrow_) private returns (uint256 collateral_) {
        _execute(_actSupply(A.ID_XAUT_USD1, IERC20(A.USD1).balanceOf(address(vault))));
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), 0, "precondition: no free USD1");
        collateral_ = (borrow_ * 1e18 * 10) / (3 * _priceOf(A.BTCB));
        _fund(A.BTCB, address(vault), collateral_);
        _refreshMarkets();
    }

    /// @dev Callback of the funding test: supply the flashed amount, post the collateral, borrow the same amount.
    function _fundingCallback(
        bytes32 market_,
        uint256 amount_,
        uint256 collateral_
    ) private view returns (FuseAction[] memory) {
        return
            _three(
                _actSupply(market_, amount_),
                _actDepositCollateral(market_, collateral_),
                _actBorrow(market_, amount_)
            );
    }

    function _supplyTopic() private pure returns (bytes32) {
        return ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter.selector;
    }

    function _collateralTopic() private pure returns (bytes32) {
        return ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter.selector;
    }

    function _borrowTopic() private pure returns (bytes32) {
        return ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter.selector;
    }

    function _flashTopic() private pure returns (bytes32) {
        return ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter.selector;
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
