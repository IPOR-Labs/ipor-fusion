// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {MarketParams, Market, Position, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {IMoolah} from "../../../contracts/fuses/lista_lending/ext/IMoolah.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {ListaLendingNavCalculator} from "./ListaLendingNavCalculator.sol";
import {
    IMoolahTest,
    IMoolahBrokerWriteOffTest,
    IListaOracleTest,
    IListaResilientOracleConfigTest,
    IListaInterestRateModelTest
} from "./ListaLendingTestInterfaces.sol";

/// @dev Minimal broker that Moolah accepts for a market: it only answers the four getters Moolah checks when a
///      MANAGER attaches a broker. It lets the tests attach a broker to a plain market.
contract ListaLendingMockBroker {
    bytes32 public immutable MARKET_ID;
    address public immutable LOAN_TOKEN;
    address public immutable COLLATERAL_TOKEN;
    address public immutable MOOLAH;

    constructor(bytes32 marketId_, address loanToken_, address collateralToken_) {
        MARKET_ID = marketId_;
        LOAN_TOKEN = loanToken_;
        COLLATERAL_TOKEN = collateralToken_;
        MOOLAH = A.MOOLAH;
    }

    /// @dev Moolah replaces the Moolah debt of a borrower with this value in its health check once a broker is
    ///      attached; the mock reports no debt for everybody, like a broker that does not know direct borrowers.
    function getUserTotalDebt(address) external pure returns (uint256) {
        return 0;
    }

    /// @dev Write-off entry point: Moolah accepts the call only from the market's broker and takes any borrower.
    function writeOff(MarketParams memory marketParams_, address borrower_, uint256 shares_) external {
        IMoolahBrokerWriteOffTest(MOOLAH).liquidateBrokerPosition(marketParams_, borrower_, shares_);
    }
}

/// @dev Shared helpers of the Moolah rules suites: market words for the broker and BNB markets, a position on the
///      plain BTCB -> USD1 market, event expectations and the "refused, nothing changed" check.
abstract contract ListaLendingMoolahRulesBase is ListaLendingForkTestBase {
    bytes32 internal constant MARKET = A.ID_BTCB_USD1;
    uint256 internal constant BORROW = 20_000e18;
    bytes32 internal constant MANAGER_ROLE = keccak256("MANAGER");
    bytes32 internal constant PAUSER_ROLE = keccak256("PAUSER");
    address internal constant OTHER = address(0xBEEF);
    address internal constant BORROWER = address(0xB0770);

    /// @dev Default words plus the native-provider market, the broker market and the slisBNB collateral word.
    function _market65Substrates() internal view override returns (bytes32[] memory words_) {
        bytes32[] memory base = super._market65Substrates();
        words_ = new bytes32[](base.length + 3);
        for (uint256 i; i < base.length; ++i) {
            words_[i] = base[i];
        }
        words_[base.length] = A.ID_BNB_USD1;
        words_[base.length + 1] = A.ID_SLISBNB_WBNB_BROKER;
        words_[base.length + 2] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
    }

    /// @dev Liquidity, BTCB collateral at a third of the LLTV (plus spare collateral for the collateral actions)
    ///      and a USD1 loan on the plain BTCB market.
    function _openPosition() internal returns (uint256 collateral) {
        MarketParams memory p = _params(MARKET);
        uint256 debtUsd8 = (BORROW * _listaPrice(A.USD1)) / 1e18;
        uint256 neededUsd8 = (debtUsd8 * 3e18) / p.lltv;
        collateral = (neededUsd8 * 10 ** IERC20Metadata(A.BTCB).decimals()) / _listaPrice(A.BTCB);

        _execute(_actSupply(MARKET, 50_000e18));
        _fund(A.BTCB, address(vault), collateral + 1e18);
        _execute(_actDepositCollateral(MARKET, collateral));
        _execute(_actBorrow(MARKET, BORROW));
        assertGt(_position(MARKET).borrowShares, 0, "setup: debt exists");
    }

    /// @dev `borrower_` posts BTCB collateral at about 1.6 times the debt value and borrows `assets_` USD1 directly
    ///      from Moolah on the plain market (no fuse).
    function _borrowDirect(address borrower_, uint256 assets_) internal returns (uint256 collateral_) {
        MarketParams memory params = _params(MARKET);
        collateral_ = (((assets_ * _priceOf(A.USD1)) / _priceOf(A.BTCB)) * 1e18 * 13) / (params.lltv * 10);

        _fund(A.BTCB, borrower_, collateral_);
        vm.startPrank(borrower_);
        IERC20(A.BTCB).approve(A.MOOLAH, collateral_);
        _moolah().supplyCollateral(params, collateral_, borrower_, "");
        _moolah().borrow(params, assets_, 0, borrower_, borrower_);
        vm.stopPrank();
    }

    function _str(string memory message_) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", message_);
    }

    function _enforcedPause() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Pausable.EnforcedPause.selector);
    }

    function _unauthorized(address account_, bytes32 role_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account_, role_);
    }

    /// @dev The action reverts with `err_`; nothing moved: the position of `market_` is identical and no allowance
    ///      to Moolah is left.
    function _assertRefused(bytes32 market_, FuseAction memory action_, bytes memory err_) internal {
        Position memory before = _position(market_);
        vm.expectRevert(err_);
        _execute(action_);
        _assertSamePosition(market_, before, "a refused action changes nothing");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
    }

    function _assertSamePosition(bytes32 market_, Position memory before_, string memory message_) internal view {
        Position memory now_ = _position(market_);
        assertEq(now_.supplyShares, before_.supplyShares, string.concat(message_, ": supply shares"));
        assertEq(now_.borrowShares, before_.borrowShares, string.concat(message_, ": borrow shares"));
        assertEq(now_.collateral, before_.collateral, string.concat(message_, ": collateral"));
    }

    function _expectSupplyEnter(bytes32 market_, address asset_, uint256 amount_) internal {
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseEnter(address(supplyFuse), asset_, market_, amount_);
    }

    function _expectSupplyExit(bytes32 market_, address asset_, uint256 amount_) internal {
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), asset_, market_, amount_);
    }

    function _expectCollateralEnter(bytes32 market_, address asset_, uint256 amount_) internal {
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            asset_,
            market_,
            amount_
        );
    }

    function _expectCollateralExit(bytes32 market_, address asset_, uint256 amount_) internal {
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            asset_,
            market_,
            amount_
        );
    }

    function _expectBorrowEnter(bytes32 market_) internal {
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter(address(borrowFuse), market_, 0, 0);
    }

    function _expectBorrowExit(bytes32 market_) internal {
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingBorrowFuse.ListaLendingBorrowFuseExit(address(borrowFuse), market_, 0, 0);
    }
}

/// @title ListaLendingMoolahRulesForkTest
/// @notice IL-9834 T18 (K11): the rules of Lista (Moolah) pass through the fuses unchanged: pause, market whitelist,
///         vault blacklist, minimum loan, broker markets and a lender on a native-provider market. Every refusal has
///         a twin that passes. Fork block offset 12, no `vm.warp`.
contract ListaLendingMoolahRulesForkTest is ListaLendingMoolahRulesBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 12;
    }

    // ---
    // pause
    // ---

    /// @dev While Moolah is paused every money movement of every fuse reverts with `EnforcedPause()` and changes
    ///      nothing. Twin: the same six actions pass before the pause (`_openPosition` runs the first four, the last
    ///      two run here) and after the MANAGER unpauses (next test).
    function testShouldRefuseEveryMoneyMovement_WhenMoolahIsPaused() external {
        _openPosition();
        _pauseMoolah();
        assertTrue(IMoolahTest(A.MOOLAH).paused(), "Moolah is paused");

        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), _enforcedPause());
        _assertRefused(MARKET, _actWithdraw(MARKET, 1_000e18), _enforcedPause());
        _assertRefused(MARKET, _actDepositCollateral(MARKET, 1e15), _enforcedPause());
        _assertRefused(MARKET, _actWithdrawCollateral(MARKET, 1e15), _enforcedPause());
        _assertRefused(MARKET, _actBorrow(MARKET, 1_000e18), _enforcedPause());
        _assertRefused(MARKET, _actRepay(MARKET, 1_000e18), _enforcedPause());
        _assertRefused(MARKET, _actRepayShares(MARKET, 1e6), _enforcedPause());
    }

    /// @dev Valuation keeps working during the pause: the markets refresh and NAV equals the independent
    ///      calculation. Deposits of the vault users (idle USD1 only) are not a Moolah call and still work.
    function testShouldKeepValuationWorking_WhenMoolahIsPaused() external {
        _openPosition();
        _refreshAndAssertNav("before pause");
        uint256 navBefore = _navVault();

        _pauseMoolah();
        assertTrue(IMoolahTest(A.MOOLAH).paused(), "Moolah is paused");

        _refreshAndAssertNav("refresh while paused");
        assertApproxEqRel(_navVault(), navBefore, 1e12, "NAV unchanged by the pause");

        _deposit(1_000e18);
        assertApproxEqRel(_navVault(), navBefore + 1_000e18, 1e12, "NAV after a user deposit while paused");
    }

    /// @dev The PAUSER pauses but cannot unpause (only the MANAGER role can); a random account can do neither.
    ///      After the MANAGER unpauses, the actions that were refused pass through our fuse (event and position).
    function testShouldAllowOnlyManagerToUnpause_ThenMoneyMovesAgain() external {
        _openPosition();

        vm.prank(OTHER);
        vm.expectRevert(_unauthorized(OTHER, PAUSER_ROLE));
        IMoolahTest(A.MOOLAH).pause();

        _pauseMoolah();
        vm.prank(A.PAUSER_SAFE);
        vm.expectRevert(_unauthorized(A.PAUSER_SAFE, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).unpause();
        vm.prank(OTHER);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).unpause();
        assertTrue(IMoolahTest(A.MOOLAH).paused(), "still paused");
        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), _enforcedPause());

        _unpauseMoolah();
        assertFalse(IMoolahTest(A.MOOLAH).paused(), "unpaused by the MANAGER");

        uint256 sharesBefore = _position(MARKET).supplyShares;
        _expectSupplyEnter(MARKET, A.USD1, 1_000e18);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(_position(MARKET).supplyShares, sharesBefore, "supply works again");

        uint256 debtBefore = _position(MARKET).borrowShares;
        _expectBorrowExit(MARKET);
        _execute(_actRepay(MARKET, 1_000e18));
        assertLt(_position(MARKET).borrowShares, debtBefore, "repay works again");
        _assertAllowanceZero(A.USD1);
        _assertNav("after unpause");
    }

    // ---
    // market whitelist
    // ---

    /// @dev With a non-empty whitelist on the market, our vault (not on it) cannot supply, supply collateral or
    ///      borrow (`not whitelist`), while withdraw, withdraw collateral and repay pass. Twin: after the MANAGER
    ///      adds the vault, the three refused entries pass.
    function testShouldRefuseEntries_WhenVaultIsNotOnMarketWhitelist() external {
        _openPosition();
        _setWhiteList(MARKET, OTHER, true);

        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), _str("not whitelist"));
        _assertRefused(MARKET, _actDepositCollateral(MARKET, 1e15), _str("not whitelist"));
        _assertRefused(MARKET, _actBorrow(MARKET, 1_000e18), _str("not whitelist"));

        // exits are not restricted
        Position memory p = _position(MARKET);
        _expectSupplyExit(MARKET, A.USD1, 1_000e18);
        _execute(_actWithdraw(MARKET, 1_000e18));
        assertLt(_position(MARKET).supplyShares, p.supplyShares, "withdraw works");

        p = _position(MARKET);
        _expectBorrowExit(MARKET);
        _execute(_actRepay(MARKET, 1_000e18));
        assertLt(_position(MARKET).borrowShares, p.borrowShares, "repay works");

        p = _position(MARKET);
        _expectCollateralExit(MARKET, A.BTCB, 1e15);
        _execute(_actWithdrawCollateral(MARKET, 1e15));
        assertEq(_position(MARKET).collateral, p.collateral - 1e15, "withdraw collateral works");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);

        // twin: the vault on the whitelist passes the three entries
        _setWhiteList(MARKET, address(vault), true);
        p = _position(MARKET);
        _expectSupplyEnter(MARKET, A.USD1, 1_000e18);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(_position(MARKET).supplyShares, p.supplyShares, "supply works for a whitelisted vault");

        p = _position(MARKET);
        _expectCollateralEnter(MARKET, A.BTCB, 1e15);
        _execute(_actDepositCollateral(MARKET, 1e15));
        assertEq(_position(MARKET).collateral, p.collateral + 1e15, "collateral works for a whitelisted vault");

        p = _position(MARKET);
        _expectBorrowEnter(MARKET);
        _execute(_actBorrow(MARKET, 1_000e18));
        assertGt(_position(MARKET).borrowShares, p.borrowShares, "borrow works for a whitelisted vault");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);
        _assertNav("whitelisted vault");
    }

    // ---
    // vault blacklist
    // ---

    /// @dev A blacklisted vault cannot supply (`blacklisted`); withdraw passes, and so do the collateral, borrow and
    ///      repay calls (the blacklist covers only the supply of the loan token; fact for the README). Twin: after
    ///      the MANAGER removes the vault from the list, supply passes.
    function testShouldRefuseSupplyAndAllowWithdraw_WhenVaultIsBlacklisted() external {
        _openPosition();
        _setVaultBlacklist(address(vault), true);

        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), _str("blacklisted"));

        Position memory p = _position(MARKET);
        _expectSupplyExit(MARKET, A.USD1, 1_000e18);
        _execute(_actWithdraw(MARKET, 1_000e18));
        assertLt(_position(MARKET).supplyShares, p.supplyShares, "withdraw works for a blacklisted vault");

        p = _position(MARKET);
        _expectCollateralEnter(MARKET, A.BTCB, 1e15);
        _execute(_actDepositCollateral(MARKET, 1e15));
        assertEq(_position(MARKET).collateral, p.collateral + 1e15, "collateral works for a blacklisted vault");

        p = _position(MARKET);
        _expectBorrowEnter(MARKET);
        _execute(_actBorrow(MARKET, 1_000e18));
        assertGt(_position(MARKET).borrowShares, p.borrowShares, "borrow works for a blacklisted vault");

        p = _position(MARKET);
        _expectBorrowExit(MARKET);
        _execute(_actRepay(MARKET, 1_000e18));
        assertLt(_position(MARKET).borrowShares, p.borrowShares, "repay works for a blacklisted vault");
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.BTCB);

        _setVaultBlacklist(address(vault), false);
        p = _position(MARKET);
        _expectSupplyEnter(MARKET, A.USD1, 1_000e18);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(_position(MARKET).supplyShares, p.supplyShares, "supply works after the removal");
        _assertAllowanceZero(A.USD1);
        _assertNav("after blacklist removal");
    }

    // ---
    // minimum loan
    // ---

    /// @dev A first loan below the market minimum (about 15 USD) is refused by Moolah (`remain borrow too low`),
    ///      by assets and by shares; the minimum itself passes.
    function testShouldRefuseBorrowBelowMinimumLoan_AndAllowTheMinimum() external {
        _execute(_actSupply(MARKET, 50_000e18));
        _fund(A.BTCB, address(vault), 1e18);
        _execute(_actDepositCollateral(MARKET, 1e18));

        uint256 minLoan = IMoolahTest(A.MOOLAH).minLoan(_params(MARKET));
        uint256 minUsd8 = (minLoan * _listaPrice(A.USD1)) / 1e18;
        assertGt(minUsd8, 14e8, "minimum loan above 14 USD");
        assertLt(minUsd8, 16e8, "minimum loan below 16 USD");

        _assertRefused(MARKET, _actBorrow(MARKET, minLoan - 1), _str("remain borrow too low"));
        _assertRefused(MARKET, _actBorrowShares(MARKET, 1), _str("remain borrow too low"));

        _expectBorrowEnter(MARKET);
        _execute(_actBorrow(MARKET, minLoan));
        assertGt(_position(MARKET).borrowShares, 0, "a loan of exactly the minimum passes");
        assertGe(_assetsOf(MARKET).borrowAssets, minLoan, "debt at least the minimum");
        _assertAllowanceZero(A.USD1);
        _assertNav("after minimum borrow");
    }

    // ---
    // broker markets
    // ---

    /// @dev On the broker market (loan token WBNB) borrowing through our fuse is refused (`not broker`), while the
    ///      lender side works: supply and withdraw of WBNB through the fuses, event and position.
    function testShouldRefuseBorrow_AndAllowSupplyWithdraw_OnBrokerMarket() external {
        bytes32 market = A.ID_SLISBNB_WBNB_BROKER;
        _fund(A.WBNB, address(vault), 10e18);

        _assertRefused(market, _actBorrow(market, 1e18), _str("not broker"));
        _assertRefused(market, _actBorrowShares(market, 1e6), _str("not broker"));

        Position memory p = _position(market);
        _expectSupplyEnter(market, A.WBNB, 10e18);
        _execute(_actSupply(market, 10e18));
        assertGt(_position(market).supplyShares, p.supplyShares, "supply works on a broker market");
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), 0, "WBNB left the vault");
        _assertAllowanceZero(A.WBNB);

        p = _position(market);
        _expectSupplyExit(market, A.WBNB, 4e18);
        _execute(_actWithdraw(market, 4e18));
        assertLt(_position(market).supplyShares, p.supplyShares, "withdraw works on a broker market");
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), 4e18, "WBNB came back");
        _assertAllowanceZero(A.WBNB);
        _assertNav("broker market lender");
    }

    /// @dev Repay on the broker market with real debt of the vault is refused (`not broker`), by assets and by
    ///      shares. The debt is built while the MANAGER detaches the broker and the provider (direct collateral and
    ///      borrow only then work), where repay passes (twin); after the broker is attached again it is refused.
    ///      The lender side keeps working.
    function testShouldRefuseRepay_WhenBrokerIsAttachedToMarketWithDebt() external {
        bytes32 market = A.ID_SLISBNB_WBNB_BROKER;
        address broker = _moolah().idToMarketParams(_id(market)).oracle;
        assertEq(IMoolah(A.MOOLAH).brokers(_id(market)), broker, "the broker market has its broker");
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "and a slisBNB provider");

        _setMarketBroker(market, broker, false);
        _setProvider(market, A.SLISBNB_PROVIDER, false);
        assertEq(IMoolah(A.MOOLAH).brokers(_id(market)), address(0), "broker detached");

        _fund(A.WBNB, address(vault), 50e18);
        _fund(A.SLISBNB, address(vault), 10e18);
        _execute(_actSupply(market, 50e18));
        _execute(_actDepositCollateral(market, 10e18));
        _expectBorrowEnter(market);
        _execute(_actBorrow(market, 5e18));
        assertGt(_position(market).borrowShares, 0, "debt exists on the former broker market");

        // twin: without a broker repay passes
        Position memory p = _position(market);
        _expectBorrowExit(market);
        _execute(_actRepay(market, 1e18));
        assertLt(_position(market).borrowShares, p.borrowShares, "repay works while no broker is attached");
        _assertAllowanceZero(A.WBNB);

        _setMarketBroker(market, broker, true);
        _assertRefused(market, _actRepay(market, 1e18), _str("not broker"));
        _assertRefused(market, _actRepayShares(market, 1e6), _str("not broker"));
        _assertRefused(market, _actBorrow(market, 1e18), _str("not broker"));

        // the lender side is not affected
        p = _position(market);
        _expectSupplyExit(market, A.WBNB, 1e18);
        _execute(_actWithdraw(market, 1e18));
        assertLt(_position(market).supplyShares, p.supplyShares, "withdraw works with a broker attached");
        _assertAllowanceZero(A.WBNB);
    }

    /// @dev A broker attached by the MANAGER to a plain market with debt blocks repay and borrow (`not broker`) of
    ///      the vault, supply and withdraw still work (fact for the README). Twin: after the MANAGER detaches the
    ///      broker, repay passes again. Only the MANAGER role can attach.
    function testShouldBlockRepay_WhenManagerAttachesBrokerToPlainMarket() external {
        _openPosition();
        ListaLendingMockBroker broker = new ListaLendingMockBroker(MARKET, A.USD1, A.BTCB);

        vm.prank(OTHER);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).setMarketBroker(_id(MARKET), address(broker), true);
        assertTrue(IMoolahTest(A.MOOLAH).hasRole(MANAGER_ROLE, A.MANAGER_SAFE), "the manager Safe holds MANAGER");

        _setMarketBroker(MARKET, address(broker), true);
        assertEq(IMoolah(A.MOOLAH).brokers(_id(MARKET)), address(broker), "broker attached");

        _assertRefused(MARKET, _actRepay(MARKET, 1_000e18), _str("not broker"));
        _assertRefused(MARKET, _actRepayShares(MARKET, 1e6), _str("not broker"));
        _assertRefused(MARKET, _actBorrow(MARKET, 1_000e18), _str("not broker"));

        Position memory p = _position(MARKET);
        _expectSupplyEnter(MARKET, A.USD1, 1_000e18);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(_position(MARKET).supplyShares, p.supplyShares, "supply works with a broker attached");

        p = _position(MARKET);
        _expectSupplyExit(MARKET, A.USD1, 1_000e18);
        _execute(_actWithdraw(MARKET, 1_000e18));
        assertLt(_position(MARKET).supplyShares, p.supplyShares, "withdraw works with a broker attached");

        _setMarketBroker(MARKET, address(broker), false);
        assertEq(IMoolah(A.MOOLAH).brokers(_id(MARKET)), address(0), "broker detached");
        p = _position(MARKET);
        _expectBorrowExit(MARKET);
        _execute(_actRepay(MARKET, 1_000e18));
        assertLt(_position(MARKET).borrowShares, p.borrowShares, "repay works again");
        _assertAllowanceZero(A.USD1);
        _assertNav("after broker removal");
    }

    // ---
    // native-provider market, lender side
    // ---

    /// @dev The WBNB -> USD1 market has a collateral provider (BNBProvider); the lender side is untouched: supply
    ///      and withdraw USD1 through the fuses, partial and full exit.
    function testShouldSupplyAndWithdrawUsd1_OnNativeProviderMarket() external {
        bytes32 market = A.ID_BNB_USD1;
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.WBNB), A.BNB_PROVIDER, "the market has the BNB provider");
        uint256 idleStart = IERC20(A.USD1).balanceOf(address(vault));

        Position memory p = _position(market);
        _expectSupplyEnter(market, A.USD1, 5_000e18);
        _execute(_actSupply(market, 5_000e18));
        assertGt(_position(market).supplyShares, p.supplyShares, "supply works on the BNB market");
        assertApproxEqAbs(_assetsOf(market).supplyAssets, 5_000e18, 10, "supplied assets");
        _assertAllowanceZero(A.USD1);
        _assertNav("BNB market supply");

        p = _position(market);
        _expectSupplyExit(market, A.USD1, 2_000e18);
        _execute(_actWithdraw(market, 2_000e18));
        assertLt(_position(market).supplyShares, p.supplyShares, "partial withdraw works");
        assertGt(_position(market).supplyShares, 0, "a position remains");
        _assertAllowanceZero(A.USD1);
        _assertNav("BNB market partial exit");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, 0);
        _execute(_actWithdraw(market, type(uint256).max));
        assertEq(_position(market).supplyShares, 0, "full exit clears the position");
        assertApproxEqAbs(IERC20(A.USD1).balanceOf(address(vault)), idleStart, 20, "all USD1 back in the vault");
        _assertAllowanceZero(A.USD1);
        _assertNav("BNB market full exit");
    }

    // ---
    // Lista administration roles (fact for the README)
    // ---

    /// @dev Whitelist, vault blacklist, provider and broker administration need the MANAGER role (a random account
    ///      gets `AccessControlUnauthorizedAccount`); the manager Safe holds it and does change the provider and the
    ///      broker of the broker market (the checks T10 left open).
    function testShouldRequireManagerRole_ForListaAdministration() external {
        bytes32 market = A.ID_SLISBNB_WBNB_BROKER;
        address broker = _moolah().idToMarketParams(_id(market)).oracle;

        vm.startPrank(OTHER);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).setWhiteList(_id(market), OTHER, true);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).setVaultBlacklist(OTHER, true);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).setProvider(_id(market), A.SLISBNB_PROVIDER, false);
        vm.expectRevert(_unauthorized(OTHER, MANAGER_ROLE));
        IMoolahTest(A.MOOLAH).setMarketBroker(_id(market), broker, false);
        vm.stopPrank();

        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "provider untouched");
        assertEq(IMoolah(A.MOOLAH).brokers(_id(market)), broker, "broker untouched");

        _setProvider(market, A.SLISBNB_PROVIDER, false);
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), address(0), "provider removed by MANAGER");
        _setProvider(market, A.SLISBNB_PROVIDER, true);
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "provider added by MANAGER");

        _setMarketBroker(market, broker, false);
        assertEq(IMoolah(A.MOOLAH).brokers(_id(market)), address(0), "broker removed by MANAGER");
        _setMarketBroker(market, broker, true);
        assertEq(IMoolah(A.MOOLAH).brokers(_id(market)), broker, "broker added by MANAGER");
    }

    // ---
    // broker write-off and broker health check (fact for the README, D-023)
    // ---

    /// @dev A broker attached by the MANAGER writes off a direct borrower's debt against the lenders of the market
    ///      (`liquidateBrokerPosition`, gated only by `msg.sender == brokers[id]`): the borrower's debt shares go to
    ///      zero, the market's `totalSupplyAssets` falls by the written-off assets and the vault, a lender, loses its
    ///      pro-rata share of them. NAV after a refresh agrees with the calculator and drops by that loss.
    function testShouldWriteOffDirectBorrowerDebtAgainstLenders_WhenManagerAttachesBroker() external {
        uint256 vaultSupply = 50_000e18;
        uint256 borrowed = 1_000_000e18;
        _execute(_actSupply(MARKET, vaultSupply));
        uint256 collateral = _borrowDirect(BORROWER, borrowed);
        _moolah().accrueInterest(_params(MARKET));

        ListaLendingMockBroker broker = new ListaLendingMockBroker(MARKET, A.USD1, A.BTCB);
        _setMarketBroker(MARKET, address(broker), true);

        // only the broker of the market can write off
        MarketParams memory params = _params(MARKET);
        uint256 debtShares = _moolah().position(_id(MARKET), BORROWER).borrowShares;
        assertGt(debtShares, 0, "the direct borrower has debt");
        vm.expectRevert(_str("not broker"));
        IMoolahBrokerWriteOffTest(A.MOOLAH).liquidateBrokerPosition(params, BORROWER, debtShares);

        _refreshAndAssertNav("before the write-off");
        uint256 navBefore = _navVault();
        uint256 totalSupplyBefore = _moolah().market(_id(MARKET)).totalSupplyAssets;
        uint256 totalBorrowBefore = _moolah().market(_id(MARKET)).totalBorrowAssets;
        uint256 vaultSupplyBefore = _assetsOf(MARKET).supplyAssets;
        uint256 debtBefore = ListaLendingNavCalculator.assetsOf(_moolah(), _id(MARKET), BORROWER).borrowAssets;
        assertApproxEqAbs(debtBefore, borrowed, 1e15, "the borrower owes what it borrowed");

        broker.writeOff(params, BORROWER, debtShares);

        Market memory marketAfter = _moolah().market(_id(MARKET));
        uint256 writtenOff = totalSupplyBefore - uint256(marketAfter.totalSupplyAssets);
        assertEq(_moolah().position(_id(MARKET), BORROWER).borrowShares, 0, "the borrower's debt is erased");
        assertEq(_moolah().position(_id(MARKET), BORROWER).collateral, collateral, "its collateral is untouched");
        assertApproxEqAbs(writtenOff, debtBefore, 2, "lenders lose the written-off debt");
        assertEq(totalBorrowBefore - uint256(marketAfter.totalBorrowAssets), writtenOff, "and the borrow total falls");

        uint256 vaultLoss = vaultSupplyBefore - _assetsOf(MARKET).supplyAssets;
        assertApproxEqAbs(
            vaultLoss,
            (vaultSupplyBefore * writtenOff) / totalSupplyBefore,
            2,
            "the vault loses its pro-rata share"
        );
        assertGt(vaultLoss, 900e18, "the vault loses more than 900 USD1 (about 2 % of its supply)");

        _refreshAndAssertNav("after the write-off");
        assertApproxEqAbs(navBefore - _navVault(), vaultLoss, 1e12, "NAV falls by the lender loss");
    }

    /// @dev Once a broker is attached, Moolah's health check replaces the Moolah debt of a direct borrower with
    ///      `broker.getUserTotalDebt` (0 for it): the borrower withdraws ALL its collateral and stays "healthy" with
    ///      its debt shares intact. Twin: without the broker the same withdrawal is refused, and after the MANAGER
    ///      detaches the broker the borrower is unhealthy.
    function testShouldIgnoreDirectBorrowerDebtInHealthCheck_WhenBrokerIsAttached() external {
        _execute(_actSupply(MARKET, 10_000e18));
        uint256 collateral = _borrowDirect(BORROWER, 5_000e18);
        MarketParams memory params = _params(MARKET);
        assertTrue(IMoolahTest(A.MOOLAH).isHealthy(params, _id(MARKET), BORROWER), "healthy without a broker");

        // twin: no broker, the full collateral withdrawal is refused
        vm.prank(BORROWER);
        vm.expectRevert(_str("insufficient collateral"));
        _moolah().withdrawCollateral(params, collateral, BORROWER, BORROWER);

        ListaLendingMockBroker broker = new ListaLendingMockBroker(MARKET, A.USD1, A.BTCB);
        _setMarketBroker(MARKET, address(broker), true);
        uint256 debtShares = _moolah().position(_id(MARKET), BORROWER).borrowShares;

        vm.prank(BORROWER);
        _moolah().withdrawCollateral(params, collateral, BORROWER, BORROWER);

        assertEq(IERC20(A.BTCB).balanceOf(BORROWER), collateral, "the borrower took all its collateral");
        assertEq(_moolah().position(_id(MARKET), BORROWER).collateral, 0, "no collateral is left");
        assertEq(_moolah().position(_id(MARKET), BORROWER).borrowShares, debtShares, "the debt is still there");
        assertTrue(
            IMoolahTest(A.MOOLAH).isHealthy(params, _id(MARKET), BORROWER),
            "the borrower without collateral is healthy while the broker is attached"
        );

        _setMarketBroker(MARKET, address(broker), false);
        assertFalse(
            IMoolahTest(A.MOOLAH).isHealthy(params, _id(MARKET), BORROWER),
            "unhealthy once the broker is detached"
        );
    }

    // ---
    // IRM BOT role (fact for the README, D-024)
    // ---

    /// @dev The BOT holder of the market's IRM (read on chain) sets the rate cap far above the current one and the
    ///      floor to the same value, with no delay: `borrowRateView` returns the floor in the same block. A non-BOT
    ///      caller (also the MANAGER Safe) is refused with `AccessControlUnauthorizedAccount`. Both setters accrue
    ///      interest at the OLD bounds first, so nothing is booked retroactively.
    function testShouldLetIrmBotSetRateCapAndFloorWithoutDelay() external {
        _execute(_actSupply(MARKET, 10_000e18));
        _borrowDirect(BORROWER, 5_000e18);
        MarketParams memory params = _params(MARKET);
        IListaInterestRateModelTest irm = IListaInterestRateModelTest(params.irm);
        bytes32 botRole = irm.BOT();
        address bot = irm.getRoleMember(botRole, 0);
        assertTrue(IMoolahTest(address(irm)).hasRole(botRole, bot), "the BOT holder is read from the IRM");
        assertTrue(bot != address(0), "BOT holder exists");

        Id id = _id(MARKET);
        Market memory market = _moolah().market(id);
        uint256 capBefore = irm.rateCap(id);
        uint256 floorBefore = irm.rateFloor(id);
        uint256 rateBefore = irm.borrowRateView(params, market);
        assertGe(capBefore, rateBefore, "the rate is within the cap");
        uint256 newBound = capBefore * 1_000_000;
        assertGt(newBound, capBefore, "the new bound is far above the old cap");

        vm.prank(OTHER);
        vm.expectRevert(_unauthorized(OTHER, botRole));
        irm.updateRateCap(id, newBound);
        vm.prank(A.MANAGER_SAFE);
        vm.expectRevert(_unauthorized(A.MANAGER_SAFE, botRole));
        irm.updateRateCap(id, newBound);
        assertEq(irm.rateCap(id), capBefore, "refused callers changed nothing");

        // what the market holds after accrual at the old bounds
        (, , uint256 expectedBorrow, ) = MorphoBalancesLib.expectedMarketBalances(_moolah(), params);

        vm.startPrank(bot);
        irm.updateRateCap(id, newBound);
        irm.updateRateFloor(id, newBound);
        vm.stopPrank();

        assertEq(irm.rateCap(id), newBound, "cap set by the BOT, no upper bound");
        assertEq(irm.rateFloor(id), newBound, "floor set by the BOT");
        assertEq(irm.borrowRateView(params, _moolah().market(id)), newBound, "the new rate applies in the same block");
        assertEq(
            _moolah().market(id).totalBorrowAssets,
            expectedBorrow,
            "interest up to now was booked at the old rate, nothing retroactively"
        );
        assertEq(_moolah().market(id).lastUpdate, block.timestamp, "accrued at the old bounds when the cap changed");
    }

    // ---
    // Lista oracle outage (fact for the README)
    // ---

    /// @dev With every `peek` of the Lista oracle reverting, a FULL repay by shares passes (Moolah reads the price
    ///      only for the `minLoan` check, which a debt of zero skips) and so do the collateral exit without debt and
    ///      the supply withdrawal, while a partial repay, a supply, a borrow and a collateral withdrawal with debt
    ///      are refused with the oracle's revert data. The README claim that a stale oracle blocks repay holds only
    ///      for a partial repay.
    function testShouldUnwindWithFullRepay_WhenListaOracleReverts() external {
        uint256 collateral = _openPosition();
        bytes memory oracleDown = _str("lista oracle down");
        vm.mockCallRevert(A.LISTA_RESILIENT_ORACLE, abi.encodeWithSelector(IListaOracleTest.peek.selector), oracleDown);

        _assertRefused(MARKET, _actRepay(MARKET, 1_000e18), oracleDown);
        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), oracleDown);
        _assertRefused(MARKET, _actBorrow(MARKET, 1_000e18), oracleDown);
        _assertRefused(MARKET, _actWithdrawCollateral(MARKET, 1e15), oracleDown);

        // full repay: the whole debt by shares
        _expectBorrowExit(MARKET);
        _execute(_actRepay(MARKET, type(uint256).max));
        assertEq(_position(MARKET).borrowShares, 0, "the debt is repaid under a reverting oracle");
        _assertAllowanceZero(A.USD1);

        // no debt: collateral and supply exits never read the price
        Position memory p = _position(MARKET);
        _expectCollateralExit(MARKET, A.BTCB, collateral);
        _execute(_actWithdrawCollateral(MARKET, collateral));
        assertEq(_position(MARKET).collateral, p.collateral - collateral, "collateral exits without debt");
        _expectSupplyExit(MARKET, A.USD1, 1_000e18);
        _execute(_actWithdraw(MARKET, 1_000e18));
        assertLt(_position(MARKET).supplyShares, p.supplyShares, "supply exits");

        // supply still reads the price
        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), oracleDown);

        // twin: with the oracle back all of it works again
        vm.clearMockedCalls();
        p = _position(MARKET);
        _expectSupplyEnter(MARKET, A.USD1, 1_000e18);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(_position(MARKET).supplyShares, p.supplyShares, "supply works with the oracle back");
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // minimum supply
    // ---

    /// @dev A first supply that leaves a position worth less than the market minimum (`minLoan`, about 15 USD) is
    ///      refused with `remain supply too low`, the position and the allowance unchanged. The check is made on the
    ///      assets of the minted shares, so supplying exactly `minLoan` is refused too (it rounds a few wei below,
    ///      34 wei at the pinned block); a supply a thousand wei above passes.
    function testShouldRefuseSupplyBelowMinimumAndAllowValidSupply() external {
        uint256 minLoan = IMoolahTest(A.MOOLAH).minLoan(_params(MARKET));
        assertEq(_position(MARKET).supplyShares, 0, "no position yet");

        _assertRefused(MARKET, _actSupply(MARKET, minLoan - 1), _str("remain supply too low"));
        _assertRefused(MARKET, _actSupply(MARKET, minLoan), _str("remain supply too low"));

        uint256 valid = minLoan + 1_000;
        _expectSupplyEnter(MARKET, A.USD1, valid);
        _execute(_actSupply(MARKET, valid));
        assertGt(_position(MARKET).supplyShares, 0, "a supply above the minimum passes");
        assertGe(_assetsOf(MARKET).supplyAssets, minLoan, "the position is worth at least the minimum");
        _assertAllowanceZero(A.USD1);
        _assertNav("after minimum supply");
    }
}

/// @title ListaLendingMoolahIrmRateForkTest
/// @notice IL-9834 T27: what an extreme rate set by the IRM BOT does to valuation and to Moolah. Fork block offset
///         14, ONE test because it uses `vm.warp`.
contract ListaLendingMoolahIrmRateForkTest is ListaLendingMoolahRulesBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 14;
    }

    /// @dev The IRM BOT sets cap and floor to 1e15 per second (the old cap is about 1e10) with no delay and the
    ///      valuation follows: after an hour the vault, a lender, is valued about eight times higher and NAV equals
    ///      the independent calculation (the borrower's debt grows the same way, nothing caps it). At 1e21 per second
    ///      the interest no longer fits Moolah's `uint128` totals: the market refresh of the vault and every Moolah
    ///      call of the fuses revert with `max uint128 exceeded`, while `totalAssets()` keeps answering from the
    ///      stale cache. Both cases start from the same state (snapshot).
    function testShouldFollowExtremeRateAndRevertOnUint128Overflow_WhenIrmBotRaisesCapAndFloor() external {
        _execute(_actSupply(MARKET, 50_000e18));
        _borrowDirect(BORROWER, 1_000_000e18);
        MarketParams memory params = _params(MARKET);
        IListaInterestRateModelTest irm = IListaInterestRateModelTest(params.irm);
        address bot = irm.getRoleMember(irm.BOT(), 0);
        Id id = _id(MARKET);
        _refreshAndAssertNav("before");
        uint256 navBefore = _navVault();
        uint256 snapshot = vm.snapshotState();

        // case 1: 1e15 per second for an hour, the valuation follows
        _setCapAndFloor(irm, bot, id, 1e15);
        _warp(1 hours);
        _refreshAndAssertNav("1e15 per second");
        assertGt(_navVault(), navBefore * 8, "the lender is valued more than eight times higher after an hour");
        assertLt(_navVault(), navBefore * 9, "but not more than nine times");

        // case 2: 1e21 per second, the accrual overflows uint128
        vm.revertToState(snapshot);
        _setCapAndFloor(irm, bot, id, 1e21);
        _warp(1 hours);
        bytes memory overflow = _str("max uint128 exceeded");

        uint256[] memory markets = new uint256[](2);
        markets[0] = LISTA_LENDING_MARKET_ID;
        markets[1] = ERC20_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vm.expectRevert(overflow);
        vault.updateMarketsBalances(markets);

        vm.expectRevert(overflow);
        _execute(_actWithdraw(MARKET, 1_000e18));
        assertEq(_navVault(), navBefore, "totalAssets keeps answering from the stale cache");
    }

    function _setCapAndFloor(IListaInterestRateModelTest irm_, address bot_, Id id_, uint256 rate_) private {
        vm.startPrank(bot_);
        irm_.updateRateCap(id_, rate_);
        irm_.updateRateFloor(id_, rate_);
        vm.stopPrank();
    }
}

/// @title ListaLendingMoolahBrokerRateForkTest
/// @notice IL-9834 T18: the rate of a supply made directly on a broker market. Fork block offset 28, ONE test
///         because it uses `vm.warp`.
contract ListaLendingMoolahBrokerRateForkTest is ListaLendingMoolahRulesBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 28;
    }

    /// @dev After a day a supply on the plain market (with a borrower) has earned interest, while the same kind of
    ///      supply directly on the broker market earned nothing (rate 0): the interest of broker markets is settled
    ///      by the broker, not by Moolah. Both exits work after the warp.
    function testShouldEarnNothingOnBrokerMarket_WhileSupplyOnPlainMarketEarns() external {
        bytes32 broker = A.ID_SLISBNB_WBNB_BROKER;
        _fund(A.WBNB, address(vault), 10e18);
        _execute(_actSupply(MARKET, 10_000e18));
        _execute(_actSupply(broker, 10e18));
        _borrowAsSecondAccount(MARKET, 6_000e18);

        assertGt(_moolah().market(_id(broker)).totalBorrowAssets, 0, "the broker market has borrowers");
        uint256 plainBefore = _assetsOf(MARKET).supplyAssets;
        uint256 brokerBefore = _assetsOf(broker).supplyAssets;
        assertApproxEqAbs(brokerBefore, 10e18, 10, "broker market supply");

        _warp(1 days);

        assertGt(_assetsOf(MARKET).supplyAssets, plainBefore + 1e15, "the plain market pays interest");
        assertEq(_assetsOf(broker).supplyAssets, brokerBefore, "the broker market pays no interest (rate 0)");

        _expectSupplyExit(broker, A.WBNB, brokerBefore);
        _execute(_actWithdraw(broker, type(uint256).max));
        assertEq(_position(broker).supplyShares, 0, "broker market exit");
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), brokerBefore, "WBNB back in the vault");

        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, MARKET, 0);
        _execute(_actWithdraw(MARKET, type(uint256).max));
        _assertAllowanceZero(A.USD1);
        _assertAllowanceZero(A.WBNB);
    }

    /// @dev A second account posts BTCB collateral and borrows `assets_` USD1 from the plain market.
    function _borrowAsSecondAccount(bytes32 market_, uint256 assets_) private {
        MarketParams memory params = _params(market_);
        uint256 collateral = (((assets_ * _priceOf(A.USD1)) / _priceOf(A.BTCB)) * 1e18 * 13) / (params.lltv * 10);

        _fund(A.BTCB, BORROWER, collateral);
        vm.startPrank(BORROWER);
        IERC20(A.BTCB).approve(A.MOOLAH, collateral);
        _moolah().supplyCollateral(params, collateral, BORROWER, "");
        _moolah().borrow(params, assets_, 0, BORROWER, BORROWER);
        vm.stopPrank();
    }
}

/// @title ListaLendingOracleStalenessForkTest
/// @notice IL-9834 round 2 (C-008): the real Lista ResilientOracle refuses a price older than the configured
///         freshness tolerance of the token and the error passes through the supply fuse. Fork block offset 15, ONE
///         test because it uses `vm.warp`.
contract ListaLendingOracleStalenessForkTest is ListaLendingMoolahRulesBase {
    /// @dev Configured `timeDeltaTolerance` of the oracle at the fork block of this suite, in seconds.
    uint256 internal constant TOLERANCE_USD1 = 86_700;
    uint256 internal constant TOLERANCE_BTCB = 360;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 15;
    }

    /// @dev Pins the configured tolerances (USD1 86_700 s, BTCB 360 s) and, without any mock, warps first by the
    ///      BTCB tolerance plus one second and then by the USD1 tolerance plus one second in total: `peek` of the
    ///      real oracle reverts for each token. This shows a revert after "tolerance plus one second", not the exact
    ///      moment a price expires: the source prices already have some age at the fork block, so they expire
    ///      earlier. The real oracle error passes through the supply fuse unchanged; a withdrawal does not read the
    ///      oracle and still works.
    function testShouldRevertPeekWithInvalidResilientOraclePrice_WhenPriceIsOlderThanTolerance() external {
        IListaOracleTest oracle = IListaOracleTest(A.LISTA_RESILIENT_ORACLE);
        _execute(_actSupply(MARKET, 1_000e18));
        assertGt(oracle.peek(A.USD1), 0, "USD1 has a price before the time advance");
        assertGt(oracle.peek(A.BTCB), 0, "BTCB has a price before the time advance");

        IListaResilientOracleConfigTest config = IListaResilientOracleConfigTest(A.LISTA_RESILIENT_ORACLE);
        assertEq(config.getTokenConfig(A.USD1).timeDeltaTolerance, TOLERANCE_USD1, "configured tolerance of USD1");
        assertEq(config.getTokenConfig(A.BTCB).timeDeltaTolerance, TOLERANCE_BTCB, "configured tolerance of BTCB");

        _warp(TOLERANCE_BTCB + 1);
        vm.expectRevert(_str("invalid resilient oracle price"));
        oracle.peek(A.BTCB);

        _warp(TOLERANCE_USD1 - TOLERANCE_BTCB);
        vm.expectRevert(_str("invalid resilient oracle price"));
        oracle.peek(A.USD1);

        _assertRefused(MARKET, _actSupply(MARKET, 1_000e18), _str("invalid resilient oracle price"));

        uint256 sharesBefore = _position(MARKET).supplyShares;
        uint256 idleBefore = IERC20(A.USD1).balanceOf(address(vault));
        _expectSupplyExit(MARKET, A.USD1, 500e18);
        _execute(_actWithdraw(MARKET, 500e18));
        assertLt(_position(MARKET).supplyShares, sharesBefore, "supply shares fall under the stale oracle");
        assertEq(
            IERC20(A.USD1).balanceOf(address(vault)),
            idleBefore + 500e18,
            "exactly 500e18 USD1 returned to the vault under the stale oracle"
        );
        _assertAllowanceZero(A.USD1);
    }
}
