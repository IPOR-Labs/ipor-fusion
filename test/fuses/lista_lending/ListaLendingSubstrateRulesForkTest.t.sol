// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MarketParams, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {ListaLendingFlashLoanFuse} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingSubstrateRulesForkTest
/// @notice IL-9834 T16 (K6, DA-06, DA-07): substrate rules of every Lista Lending fuse on the live Moolah. A market
///         outside the list, a collateral word and a provider word passed as a market are refused in `enter` and
///         `exit` of the supply, collateral and borrow fuses (the flash loan fuse refuses a token outside market 66).
///         A missing collateral word blocks collateral supply and borrow and does not block repay and collateral
///         withdrawal. Every refusal has a twin that passes. Fork block offset 10, no `vm.warp`.
contract ListaLendingSubstrateRulesForkTest is ListaLendingForkTestBase {
    bytes32 internal constant MARKET = A.ID_BTCB_USD1;
    uint256 internal constant SUPPLY = 50_000e18;
    uint256 internal constant BORROW = 20_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 10;
    }

    // ---
    // market outside the list (K6)
    // ---

    /// @dev The slisBNB -> WBNB market exists but is not in the list: every `enter` and `exit` refuses it.
    function testShouldRefuseMarketOutsideTheListInEveryFuse() external {
        _assertEveryFuseRefuses(A.ID_SLISBNB_WBNB);
    }

    /// @dev A collateral word is granted in the list and still is not a market.
    function testShouldRefuseCollateralWordPassedAsMarket() external {
        _assertEveryFuseRefuses(ListaLendingSubstrateLib.encodeCollateral(A.BTCB));
    }

    /// @dev A provider word is granted in the list and still is not a market.
    function testShouldRefuseProviderWordPassedAsMarket() external {
        bytes32[] memory words = _market65Substrates();
        bytes32[] memory extended = new bytes32[](words.length + 1);
        for (uint256 i; i < words.length; ++i) {
            extended[i] = words[i];
        }
        extended[words.length] = ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER);
        _grantMarket65(extended);

        _assertEveryFuseRefuses(ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER));
    }

    /// @dev Twin of the refusals: the granted market passes in every action on the same position. Each action goes
    ///      through our fuse (event) and changes the Moolah position.
    function testShouldPassEveryActionOnTheGrantedMarket() external {
        uint256 collateral = _collateralForBorrow();
        _fund(A.BTCB, address(vault), collateral);

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, MARKET, 0);
        _execute(_actSupply(MARKET, SUPPLY));
        assertGt(_position(MARKET).supplyShares, 0, "supply");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(address(collateralFuse), A.BTCB, MARKET, 0);
        _execute(_actDepositCollateral(MARKET, collateral));
        assertEq(uint256(_position(MARKET).collateral), collateral, "collateral supplied");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), MARKET, 0, 0);
        _execute(_actBorrow(MARKET, BORROW));
        assertGt(_position(MARKET).borrowShares, 0, "borrow");
        _assertAllowanceZero(A.USD1);
        _assertNav("after borrow");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, type(uint256).max));
        assertEq(_position(MARKET).borrowShares, 0, "repay");
        _assertAllowanceZero(A.USD1);

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(address(collateralFuse), A.BTCB, MARKET, 0);
        _execute(_actWithdrawCollateral(MARKET, type(uint256).max));
        assertEq(uint256(_position(MARKET).collateral), 0, "collateral withdrawn");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, MARKET, 0);
        _execute(_actWithdraw(MARKET, type(uint256).max));
        assertEq(_position(MARKET).supplyShares, 0, "withdraw");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
        _assertNav("after full exit");
    }

    /// @dev The flash loan fuse has no market word: it refuses a token outside market 66. Twin: a granted token
    ///      with an empty callback passes.
    function testShouldRefuseFlashLoanTokenOutsideMarket66() external {
        FuseAction memory refused = _actFlashLoan(A.USDT, 1_000e18, new FuseAction[](0));
        vm.expectRevert(
            abi.encodeWithSelector(ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseUnsupportedToken.selector, A.USDT)
        );
        _execute(refused);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingFlashLoanFuse.ListaLendingFlashLoanFuseEnter(address(flashLoanFuse), A.USD1, 1_000e18);
        _execute(_actFlashLoan(A.USD1, 1_000e18, new FuseAction[](0)));
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // missing collateral word (DA-07)
    // ---

    /// @dev Without the BTCB collateral word, collateral supply and borrow are refused with the collateral error.
    ///      Twin: with the word both pass (see `testShouldPassEveryActionOnTheGrantedMarket`); here the word is
    ///      granted again at the end and the same actions pass.
    function testShouldBlockCollateralSupplyAndBorrowWithoutCollateralWord() external {
        uint256 collateral = _collateralForBorrow();
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actSupply(MARKET, SUPPLY));
        _grantMarket65(_withoutBtcbCollateralWord());

        FuseAction memory deposit = _actDepositCollateral(MARKET, collateral);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedCollateral.selector,
                A.BTCB
            )
        );
        _execute(deposit);

        FuseAction memory borrow = _actBorrow(MARKET, BORROW);
        vm.expectRevert(
            abi.encodeWithSelector(ListaLendingBorrowFuse.ListaLendingBorrowFuseUnsupportedCollateral.selector, A.BTCB)
        );
        _execute(borrow);

        Position memory refused = _position(MARKET);
        assertEq(uint256(refused.collateral), 0, "no collateral supplied");
        assertEq(refused.borrowShares, 0, "no debt");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), collateral, "collateral stayed in the vault");

        // twin: the same two actions pass once the word is granted again
        _grantMarket65(_market65Substrates());
        _execute(_actDepositCollateral(MARKET, collateral));
        _execute(_actBorrow(MARKET, BORROW));
        assertEq(uint256(_position(MARKET).collateral), collateral, "collateral supplied with the word");
        assertGt(_position(MARKET).borrowShares, 0, "borrow with the word");
        _assertAllowanceZero(A.BTCB);
        _assertAllowanceZero(A.USD1);
        _assertNav("with the word");
    }

    /// @dev With a position open, removing the collateral word does not block repay and collateral withdrawal (the
    ///      vault can always get its collateral back), and the NAV follows the independent calculation (collateral
    ///      without a word is not counted).
    function testShouldNotBlockRepayAndCollateralWithdrawalWithoutCollateralWord() external {
        uint256 collateral = _collateralForBorrow();
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actSupply(MARKET, SUPPLY));
        _execute(_actDepositCollateral(MARKET, collateral));
        _execute(_actBorrow(MARKET, BORROW));
        _grantMarket65(_withoutBtcbCollateralWord());
        assertGt(_position(MARKET).borrowShares, 0, "setup: debt exists");

        uint256 sharesBefore = _position(MARKET).borrowShares;
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), MARKET, 0, 0);
        _execute(_actRepay(MARKET, BORROW / 2));
        assertLt(_position(MARKET).borrowShares, sharesBefore, "partial repay went through");
        _assertAllowanceZero(A.USD1);
        _assertNav("after repay without the word");

        _execute(_actRepay(MARKET, type(uint256).max));
        assertEq(_position(MARKET).borrowShares, 0, "debt repaid");
        _assertAllowanceZero(A.USD1);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            A.BTCB,
            MARKET,
            collateral
        );
        _execute(_actWithdrawCollateral(MARKET, type(uint256).max));
        assertEq(uint256(_position(MARKET).collateral), 0, "collateral withdrawn");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), collateral, "collateral back in the vault");
        _assertAllowanceZero(A.BTCB);
        _assertAllowanceZero(A.USD1);
        _assertNav("after collateral withdrawal without the word");
    }

    /// @dev DA-07 for supply: with the market word alone (no collateral word, no provider word) supply and full
    ///      withdraw pass; each goes through our fuse (event) and changes the Moolah position.
    function testShouldSupplyAndWithdrawWithMarketWordAlone() external {
        bytes32[] memory words = new bytes32[](1);
        words[0] = MARKET;
        _grantMarket65(words);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), A.USD1, MARKET, SUPPLY);
        _execute(_actSupply(MARKET, SUPPLY));
        assertGt(_position(MARKET).supplyShares, 0, "supply with the market word alone");
        _assertAllowanceZero(A.USD1);
        _assertNav("after supply with the market word alone");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, MARKET, 0);
        _execute(_actWithdraw(MARKET, type(uint256).max));
        assertEq(_position(MARKET).supplyShares, 0, "full withdraw with the market word alone");
        _assertAllowanceZero(A.USD1);
        _assertNav("after withdraw with the market word alone");
    }

    // ---
    // helpers (local)
    // ---

    /// @dev Every `enter` and `exit` of the supply, collateral and borrow fuses refuses `market_` with the fuse's
    ///      own error (by selector, with arguments). Nothing moves: the position stays empty.
    function _assertEveryFuseRefuses(bytes32 market_) private {
        bytes4 supplySel = ListaLendingSupplyFuse.ListaLendingSupplyFuseUnsupportedMarket.selector;
        bytes4 collateralSel = ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedMarket.selector;
        bytes4 borrowSel = ListaLendingBorrowFuse.ListaLendingBorrowFuseUnsupportedMarket.selector;

        FuseAction[7] memory actions = [
            _actSupply(market_, 1e18),
            _actWithdraw(market_, 1e18),
            _actDepositCollateral(market_, 1e18),
            _actWithdrawCollateral(market_, 1e18),
            _actBorrow(market_, 1e18),
            _actRepay(market_, 1e18),
            _actRepayShares(market_, 1e18)
        ];
        bytes4[7] memory selectors = [
            supplySel,
            supplySel,
            collateralSel,
            collateralSel,
            borrowSel,
            borrowSel,
            borrowSel
        ];
        string[7] memory names = ["enter", "exit", "enter", "exit", "enter", "exit", "exit"];

        _fund(A.BTCB, address(vault), 1e18);
        uint256 idleUsd1 = IERC20(A.USD1).balanceOf(address(vault));
        uint256 idleBtcb = IERC20(A.BTCB).balanceOf(address(vault));

        for (uint256 i; i < 7; ++i) {
            vm.expectRevert(abi.encodeWithSelector(selectors[i], names[i], market_));
            _execute(actions[i]);
        }

        assertEq(IERC20(A.USD1).balanceOf(address(vault)), idleUsd1, "USD1 did not move");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), idleBtcb, "BTCB did not move");
        assertEq(_position(MARKET).supplyShares, 0, "no supply");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
    }

    /// @dev Default list of market 65 without the BTCB collateral word (the XAUt word and both market words stay).
    function _withoutBtcbCollateralWord() private view returns (bytes32[] memory kept_) {
        bytes32[] memory words = _market65Substrates();
        bytes32 btcbWord = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        kept_ = new bytes32[](words.length - 1);
        uint256 j;
        for (uint256 i; i < words.length; ++i) {
            if (words[i] != btcbWord) {
                kept_[j++] = words[i];
            }
        }
        assertEq(j, words.length - 1, "the BTCB word must be in the default list");
    }

    /// @dev BTCB collateral worth three times the debt at the LLTV, so the borrow is safe.
    function _collateralForBorrow() private view returns (uint256) {
        MarketParams memory p = _params(MARKET);
        uint256 debtUsd8 = (BORROW * _listaPrice(A.USD1)) / 1e18;
        uint256 neededUsd8 = (debtUsd8 * 3e18) / p.lltv;
        return (neededUsd8 * 1e18) / _listaPrice(A.BTCB);
    }
}
