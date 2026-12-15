// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorphoBase, MarketParams, Market, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {IMoolahTest} from "./ListaLendingTestInterfaces.sol";

/// @title ListaLendingInstantWithdrawForkTest
/// @notice Fork suite of the instant withdraw of `ListaLendingSupplyFuse` (IL-9834 T13, scenario K10) on the real
///         Moolah: a user withdrawal pulls USD1 from Lista, partial liquidity, a Lista pause, a second source and
///         an entry the vault skips. Fork block offset 4, no `vm.warp`.
/// @dev Liquidity is shaped through a plain borrower account (collateral from `deal`, a real borrow on Moolah), so
///      no amount depends on the block: every amount is computed from the Moolah views.
contract ListaLendingInstantWithdrawForkTest is ListaLendingForkTestBase {
    address internal constant BORROWER = address(0xB0B0B0);

    /// @dev The vault pulls `assets + 10` from the markets (PlasmaVault WITHDRAW_FROM_MARKETS_OFFSET).
    uint256 internal constant PULL_OFFSET = 10;
    /// @dev USD1 reverts with a string when the vault balance is short.
    string internal constant USD1_TRANSFER_REVERT = "ERC20: transfer amount exceeds balance";

    uint256 internal constant SUPPLY_A = 40_000e18;
    uint256 internal constant SUPPLY_B = 40_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 4;
    }

    // ---
    // K10: user withdrawal pulls USD1 from Lista
    // ---

    /// @dev The user asks for more than the idle USD1; the vault pulls exactly the missing part through our fuse.
    function testShouldPullMissingUsd1FromListaOnUserWithdraw() external {
        _configureInstantWithdraw(_one32(A.ID_BTCB_USD1));
        _execute(_actSupply(A.ID_BTCB_USD1, SUPPLY_A));

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 7_000e18;
        uint256 supplyBefore = _assetsOf(A.ID_BTCB_USD1).supplyAssets;
        uint256 sharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(
            address(supplyFuse),
            A.USD1,
            A.ID_BTCB_USD1,
            7_000e18 + PULL_OFFSET
        );
        _userWithdraw(want);

        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the requested USD1");
        assertLt(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "Moolah position must shrink");
        assertApproxEqAbs(
            supplyBefore - _assetsOf(A.ID_BTCB_USD1).supplyAssets,
            7_000e18,
            10,
            "Moolah gave exactly the missing amount"
        );
        assertEq(IERC20(A.USD1).balanceOf(address(vault)), PULL_OFFSET, "only the pull offset stays idle");
        _assertAllowanceZero(A.USD1);
        _assertNav("after user withdrawal");
    }

    /// @dev Twin: a user withdrawal covered by the idle USD1 does not touch Lista at all.
    function testShouldNotCallFuseWhenIdleCoversUserWithdraw() external {
        _configureInstantWithdraw(_one32(A.ID_BTCB_USD1));
        _execute(_actSupply(A.ID_BTCB_USD1, SUPPLY_A));
        uint256 sharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));

        vm.recordLogs();
        _userWithdraw(idle / 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 0, "no Exit event");
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "Moolah position untouched");
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // K10: partial liquidity
    // ---

    /// @dev Market A has less free liquidity than the vault position: the fuse trims the pull to the liquidity and
    ///      the second source B pays the rest, the user gets the full amount.
    function testShouldTrimToFreeLiquidityAndLetSecondSourcePayTheRest() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));
        uint256 liquidityA = 3_000e18;
        _drainLiquidity(A.ID_BTCB_USD1, liquidityA);

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + liquidityA + 9_000e18;
        uint256 aBefore = _assetsOf(A.ID_BTCB_USD1).supplyAssets;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;
        assertGt(aBefore, liquidityA, "the position of A exceeds its liquidity");
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.recordLogs();
        _userWithdraw(want);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 2, "two Exit events");
        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector), 0, "no failure");
        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the requested USD1");
        assertApproxEqAbs(aBefore - _assetsOf(A.ID_BTCB_USD1).supplyAssets, liquidityA, 10, "A trimmed to liquidity");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 9_000e18, 10, "B paid the rest");
        _assertAllowanceZero(A.USD1);
        _assertNav("after trimmed pull");
    }

    /// @dev First entry has no liquidity at all (no Moolah call, no event, no failure), the second entry pays.
    function testShouldSkipEntryWithoutLiquidityAndLetSecondPay() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));
        _drainLiquidity(A.ID_BTCB_USD1, 0);

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 6_000e18;
        uint256 aSharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.recordLogs();
        _userWithdraw(want);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 1, "one Exit event");
        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector), 0, "no failure");
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, aSharesBefore, "A untouched");
        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the requested USD1");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 6_000e18, 10, "B paid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after second source pull");
    }

    /// @dev Only one source and not enough liquidity: the fuse pulls what is free, the vault cannot serve the rest
    ///      and the whole withdrawal reverts (nothing is lost, the position stays).
    function testShouldRevertWhenListaLiquidityPlusIdleIsTooSmall() external {
        _configureInstantWithdraw(_one32(A.ID_BTCB_USD1));
        _execute(_actSupply(A.ID_BTCB_USD1, SUPPLY_A));
        uint256 liquidityA = 3_000e18;
        _drainLiquidity(A.ID_BTCB_USD1, liquidityA);

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 sharesBefore = _position(A.ID_BTCB_USD1).supplyShares;

        vm.expectRevert(abi.encodeWithSignature("Error(string)", USD1_TRANSFER_REVERT));
        _userWithdraw(idle + liquidityA + 1_000e18);
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "position unchanged after the revert");

        // twin: the amount that the free liquidity covers passes
        _userWithdraw(idle + liquidityA);
        assertApproxEqAbs(_liquidityOf(A.ID_BTCB_USD1), 0, 10, "liquidity pulled");
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // K10: Lista pause
    // ---

    /// @dev Pause: the free USD1 is still paid out; the market is skipped by the fuse (`ExitFailed`) and above the
    ///      free USD1 the vault withdrawal reverts. Twin: after unpause the same withdrawal passes.
    function testShouldSkipMarketOnListaPauseAndPayFreeFunds() external {
        _configureInstantWithdraw(_one32(A.ID_BTCB_USD1));
        _execute(_actSupply(A.ID_BTCB_USD1, SUPPLY_A));
        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 sharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        _pauseMoolah();

        // free funds are paid out while Moolah is paused, Moolah is not called
        vm.recordLogs();
        _userWithdraw(idle / 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector), 0, "no call");
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "position untouched in the pause");

        // above the free funds: the fuse fails softly (event emitted), the vault then lacks the USD1 and reverts
        uint256 idleNow = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idleNow + 5_000e18;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed(address(supplyFuse), A.USD1, A.ID_BTCB_USD1);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", USD1_TRANSFER_REVERT));
        _userWithdraw(want);
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "position untouched after the revert");
        _assertAllowanceZero(A.USD1);

        // twin: after unpause the same withdrawal is served by Lista
        _unpauseMoolah();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(
            address(supplyFuse),
            A.USD1,
            A.ID_BTCB_USD1,
            5_000e18 + PULL_OFFSET
        );
        _userWithdraw(want);
        assertLt(_position(A.ID_BTCB_USD1).supplyShares, sharesBefore, "position shrank after the unpause");
        _assertAllowanceZero(A.USD1);
        _assertNav("after unpause");
    }

    /// @dev Pause on the first source only matters through the vault loop: with Moolah paused both entries fail
    ///      softly, `ExitFailed` is emitted for each market, and the free USD1 still leaves the vault.
    function testShouldEmitExitFailedForEveryMarketOnPause() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));
        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        _pauseMoolah();

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed(address(supplyFuse), A.USD1, A.ID_BTCB_USD1);
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed(address(supplyFuse), A.USD1, A.ID_XAUT_USD1);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", USD1_TRANSFER_REVERT));
        _userWithdraw(idle + 1_000e18);
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // K10: an entry without the market word is skipped by the vault
    // ---

    /// @dev Entry 0 names a market that is no longer granted on market 65: the fuse reverts with data, the vault
    ///      skips it (`InstantWithdrawalFuseFailed` with the fuse selector) and entry 1 pays. Twin: with the word
    ///      granted entry 0 pays.
    function testShouldSkipEntryWhoseMarketWordIsNotGranted() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));

        // revoke the BTCB market word, keep the XAUt market word
        bytes32[] memory words = new bytes32[](1);
        words[0] = A.ID_XAUT_USD1;
        _grantMarket65(words);

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 4_000e18;
        uint256 aSharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.expectEmit(false, false, false, true, address(vault));
        emit PlasmaVault.InstantWithdrawalFuseFailed(
            address(supplyFuse),
            0,
            ListaLendingSupplyFuse.ListaLendingSupplyFuseUnsupportedMarket.selector
        );
        _userWithdraw(want);

        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the requested USD1");
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, aSharesBefore, "A untouched");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 4_000e18, 10, "B paid");
        _assertAllowanceZero(A.USD1);

        // twin: grant the word again, entry 0 pays now
        words = new bytes32[](2);
        words[0] = A.ID_BTCB_USD1;
        words[1] = A.ID_XAUT_USD1;
        _grantMarket65(words);
        uint256 aBefore = _assetsOf(A.ID_BTCB_USD1).supplyAssets;
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, A.ID_BTCB_USD1, 2_000e18);
        _userWithdraw(2_000e18);
        assertApproxEqAbs(aBefore - _assetsOf(A.ID_BTCB_USD1).supplyAssets, 2_000e18, 10, "A pays when granted");
        _assertAllowanceZero(A.USD1);
        _assertNav("after twin");
    }

    /// @dev Entry 0 is stored without the market word (the params hold only the amount): the fuse reverts with a
    ///      Panic (index out of bounds, data present), the vault skips it and entry 1 pays.
    function testShouldSkipEntryWithoutMarketWordInParams() external {
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));

        InstantWithdrawalFusesParamsStruct[] memory cfg = new InstantWithdrawalFusesParamsStruct[](2);
        bytes32[] memory shortParams = new bytes32[](1);
        cfg[0] = InstantWithdrawalFusesParamsStruct({fuse: address(supplyFuse), params: shortParams});
        bytes32[] memory fullParams = new bytes32[](2);
        fullParams[1] = A.ID_XAUT_USD1;
        cfg[1] = InstantWithdrawalFusesParamsStruct({fuse: address(supplyFuse), params: fullParams});
        vm.prank(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vault)).configureInstantWithdrawalFuses(cfg);

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 4_000e18;
        uint256 aSharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;

        vm.expectEmit(false, false, false, true, address(vault));
        emit PlasmaVault.InstantWithdrawalFuseFailed(address(supplyFuse), 0, bytes4(keccak256("Panic(uint256)")));
        _userWithdraw(want);

        assertEq(_position(A.ID_BTCB_USD1).supplyShares, aSharesBefore, "A untouched");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 4_000e18, 10, "B paid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after panic skip");
    }

    /// @dev One Lista entry fails softly inside the `try` (Moolah.withdraw of the BTCB market reverts with data): the
    ///      fuse emits `ExitFailed` and reports 0, the vault does NOT skip the entry (no `InstantWithdrawalFuseFailed`)
    ///      and the next entry pays, so the withdrawal SUCCEEDS (DA-09 in a successful withdrawal).
    function testShouldSkipOneMarketWithExitFailedAndStillPayFromSecond() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_two(_actSupply(A.ID_BTCB_USD1, SUPPLY_A), _actSupply(A.ID_XAUT_USD1, SUPPLY_B)));

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 5_000e18;
        uint256 aSharesBefore = _position(A.ID_BTCB_USD1).supplyShares;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        // only Moolah.withdraw of the BTCB market reverts (calldata prefix: selector + the static market params)
        vm.mockCallRevert(
            A.MOOLAH,
            abi.encodeWithSelector(IMorphoBase.withdraw.selector, _params(A.ID_BTCB_USD1)),
            abi.encodeWithSignature("Error(string)", "mocked withdraw failure")
        );

        vm.recordLogs();
        _userWithdraw(want);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector), 1, "one failure");
        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 1, "one Exit event");
        assertEq(_countLogs(logs, PlasmaVault.InstantWithdrawalFuseFailed.selector), 0, "the vault did not skip it");
        _assertExitFailedFor(logs, A.ID_BTCB_USD1);
        _assertExitFor(logs, A.ID_XAUT_USD1, 5_000e18 + PULL_OFFSET);

        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the full amount");
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, aSharesBefore, "A untouched");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 5_000e18, 10, "B paid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after soft failure of A");
    }

    /// @dev A user withdrawal that leaves 5 USD1 on Lista (below minLoan) passes: Moolah.withdraw has no minimum, the
    ///      entry exits with the pulled amount, no failure event and no skipped entry (C-014 on the instant path).
    function testShouldPayUserWithdraw_WhenRemainderIsBelowMinLoan() external {
        _configureInstantWithdraw(_one32(A.ID_BTCB_USD1));
        _execute(_actSupply(A.ID_BTCB_USD1, 50e18));
        uint256 minLoan = IMoolahTest(A.MOOLAH).minLoan(_params(A.ID_BTCB_USD1));
        assertGt(minLoan, 5e18, "precondition: minLoan must exceed the remainder");

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 45e18;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.recordLogs();
        _userWithdraw(want);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 1, "one Exit event");
        assertEq(
            _countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector),
            0,
            "no ExitFailed"
        );
        assertEq(_countLogs(logs, PlasmaVault.InstantWithdrawalFuseFailed.selector), 0, "the vault did not skip it");
        _assertExitFor(logs, A.ID_BTCB_USD1, 45e18 + PULL_OFFSET);

        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the full amount");
        uint256 remainder = _assetsOf(A.ID_BTCB_USD1).supplyAssets;
        assertGt(remainder, 0, "a remainder is left");
        assertLt(remainder, minLoan, "the remainder is below minLoan");
        assertApproxEqAbs(remainder, 5e18, 100, "remainder is about 5 USD1");
        _assertAllowanceZero(A.USD1);
        _assertNav("after withdraw below minLoan");
    }

    /// @dev Entry 0 has no position (shares == 0): the fuse returns before any Moolah call, so no `ExitFailed`, no
    ///      `Exit` for it and no vault skip; entry 1 pays. Without the early return Moolah would get `withdraw(0, 0)`.
    function testShouldSkipEmptyMarketSilentlyAndLetSecondPay() external {
        _configureInstantWithdraw(_two32(A.ID_BTCB_USD1, A.ID_XAUT_USD1));
        _execute(_actSupply(A.ID_XAUT_USD1, SUPPLY_B));
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, 0, "the vault holds no BTCB position");

        uint256 idle = IERC20(A.USD1).balanceOf(address(vault));
        uint256 want = idle + 6_000e18;
        uint256 bBefore = _assetsOf(A.ID_XAUT_USD1).supplyAssets;
        uint256 userBefore = IERC20(A.USD1).balanceOf(USER);

        vm.recordLogs();
        _userWithdraw(want);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector), 0, "no failure");
        assertEq(_countLogs(logs, PlasmaVault.InstantWithdrawalFuseFailed.selector), 0, "no vault skip");
        assertEq(_countLogs(logs, ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector), 1, "one Exit event");
        _assertExitFor(logs, A.ID_XAUT_USD1, 6_000e18 + PULL_OFFSET);
        assertEq(_position(A.ID_BTCB_USD1).supplyShares, 0, "A still empty");
        assertEq(IERC20(A.USD1).balanceOf(USER) - userBefore, want, "user received the requested USD1");
        assertApproxEqAbs(bBefore - _assetsOf(A.ID_XAUT_USD1).supplyAssets, 6_000e18, 10, "B paid");
        _assertAllowanceZero(A.USD1);
        _assertNav("after empty market skip");
    }

    // ---
    // HELPERS (local)
    // ---

    function _one32(bytes32 a_) private pure returns (bytes32[] memory r_) {
        r_ = new bytes32[](1);
        r_[0] = a_;
    }

    function _two32(bytes32 a_, bytes32 b_) private pure returns (bytes32[] memory r_) {
        r_ = new bytes32[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    /// @dev Free liquidity of `market_` now: supplied minus borrowed.
    function _liquidityOf(bytes32 market_) private view returns (uint256) {
        Market memory m = _moolah().market(_id(market_));
        return uint256(m.totalSupplyAssets) - uint256(m.totalBorrowAssets);
    }

    /// @dev A plain account takes a real USD1 loan on the BTCB market (collateral from `deal`, 3x the loan value) until
    ///      the free liquidity is `keep_`. Interest is accrued by the supply in the same block, so the views are exact.
    function _drainLiquidity(bytes32 market_, uint256 keep_) private {
        uint256 liquidity = _liquidityOf(market_);
        assertGt(liquidity, keep_, "market has to hold more liquidity than the target");
        uint256 borrowAmount = liquidity - keep_;
        MarketParams memory mp = _params(market_);
        assertEq(mp.collateralToken, A.BTCB, "drain helper is for the BTCB market");
        // loan value in USD (8 decimals) = borrowAmount / 1e10; collateral = 3 * value / price, both 18 decimals
        uint256 collateral = (borrowAmount * 3 * 1e8) / _listaPrice(A.BTCB) + 1;
        _fund(A.BTCB, BORROWER, collateral);
        vm.startPrank(BORROWER);
        IERC20(A.BTCB).approve(A.MOOLAH, collateral);
        _moolah().supplyCollateral(mp, collateral, BORROWER, bytes(""));
        _moolah().borrow(mp, borrowAmount, 0, BORROWER, BORROWER);
        vm.stopPrank();
        assertApproxEqAbs(_liquidityOf(market_), keep_, 10, "liquidity shaped");
    }

    /// @dev Asserts that the recorded logs hold a fuse `ExitFailed` event for `market_`.
    function _assertExitFailedFor(Vm.Log[] memory logs_, bytes32 market_) private view {
        bytes memory expected = abi.encode(address(supplyFuse), A.USD1, market_);
        bytes32 topic0 = ListaLendingSupplyFuse.ListaLendingSupplyFuseExitFailed.selector;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics[0] == topic0) {
                assertEq(logs_[i].data, expected, "ExitFailed payload");
                return;
            }
        }
        revert("ExitFailed not found");
    }

    /// @dev Asserts that the recorded logs hold a fuse `Exit` event for `market_` with `amount_`.
    function _assertExitFor(Vm.Log[] memory logs_, bytes32 market_, uint256 amount_) private view {
        bytes memory expected = abi.encode(address(supplyFuse), A.USD1, market_, amount_);
        bytes32 topic0 = ListaLendingSupplyFuse.ListaLendingSupplyFuseExit.selector;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics[0] == topic0) {
                assertEq(logs_[i].data, expected, "Exit payload");
                return;
            }
        }
        revert("Exit not found");
    }

    function _countLogs(Vm.Log[] memory logs_, bytes32 topic0_) private view returns (uint256 n_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                ++n_;
            }
        }
    }
}
