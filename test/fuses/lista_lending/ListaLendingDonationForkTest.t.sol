// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MarketParams} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";

/// @title ListaLendingDonationForkTest
/// @notice IL-9834 T16 (K9, DA-07, DA-11): a stranger donates XAUt collateral to the vault on the XAUt -> USD1 market.
///         XAUt is kept out of the vault setup on purpose: no price source, no collateral word in market 65 and not
///         granted in market 7 (the 65 -> 7 graph stays). The valuation ignores the donation, the Alpha takes the
///         token out with the market word alone and the priced NAV does not move. A twin test grants XAUt in
///         market 7 without a price: the withdrawal then reverts on the market 7 refresh. A donation of the loan
///         token (`supply` on behalf of the vault) is an ordinary deposit. Fork block offset 9, no `vm.warp`.
contract ListaLendingDonationForkTest is ListaLendingForkTestBase {
    address internal constant DONOR = address(0xD0A7E);

    uint256 internal constant XAUT_DONATION = 1e6; // 1 XAUt (6 decimals)

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 9;
    }

    /// @dev Market words and the BTCB collateral word only: no XAUt collateral word.
    function _market65Substrates() internal view override returns (bytes32[] memory words_) {
        words_ = new bytes32[](3);
        words_[0] = A.ID_BTCB_USD1;
        words_[1] = A.ID_XAUT_USD1;
        words_[2] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
    }

    /// @dev Market 7 without XAUt.
    function _market7Substrates() internal view override returns (bytes32[] memory words_) {
        words_ = new bytes32[](3);
        words_[0] = PlasmaVaultConfigLib.addressToBytes32(A.BTCB);
        words_[1] = PlasmaVaultConfigLib.addressToBytes32(A.WBNB);
        words_[2] = PlasmaVaultConfigLib.addressToBytes32(A.SLISBNB);
    }

    /// @dev No price source for XAUt.
    function _pricedTokens() internal view override returns (address[] memory tokens_) {
        tokens_ = new address[](4);
        tokens_[0] = A.USD1;
        tokens_[1] = A.BTCB;
        tokens_[2] = A.WBNB;
        tokens_[3] = A.SLISBNB;
    }

    // ---
    // donated collateral without a price (K9)
    // ---

    /// @dev Precondition of the suite: XAUt has no price in the vault middleware. The revert is asserted by selector.
    function testShouldHaveNoPriceForXautInTheVaultMiddleware() external {
        vm.expectRevert(IPriceOracleMiddleware.UnsupportedAsset.selector);
        oracle.getAssetPrice(A.XAUT);
        // twin: a priced token answers
        assertGt(_priceOf(A.BTCB), 0, "BTCB must be priced");
    }

    /// @dev A stranger supplies XAUt collateral on behalf of the vault. The valuation is unchanged (the collateral is
    ///      not counted without its word, no price is read), the Alpha withdraws it with the market word alone, the
    ///      token lands in the vault and the priced NAV is unchanged.
    function testShouldIgnoreDonatedXautAndLetAlphaWithdrawItWithMarketWordAlone() external {
        bytes32 market = A.ID_XAUT_USD1;
        _refreshMarkets();
        uint256 navBefore = _navVault();
        _assertNav("before donation");

        _donateXautCollateral();
        assertEq(uint256(_position(market).collateral), XAUT_DONATION, "the donation is a position of the vault");
        assertEq(IERC20(A.XAUT).balanceOf(address(vault)), 0, "the donor's token is not in the vault yet");

        // valuation unchanged: the refresh reads the position, does not price XAUt and does not revert
        _refreshMarkets();
        assertEq(_navVault(), navBefore, "valuation must not change by the donation");
        _assertNav("after donation");

        // the Alpha needs only the market word (the XAUt collateral word is not granted)
        assertFalse(
            PlasmaVaultGovernance(address(vault)).isMarketSubstrateGranted(
                LISTA_LENDING_MARKET_ID,
                ListaLendingSubstrateLib.encodeCollateral(A.XAUT)
            ),
            "precondition: no XAUt collateral word"
        );
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            A.XAUT,
            market,
            XAUT_DONATION
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));

        assertEq(uint256(_position(market).collateral), 0, "collateral position cleared");
        assertEq(IERC20(A.XAUT).balanceOf(address(vault)), XAUT_DONATION, "the token landed in the vault");
        assertEq(_navVault(), navBefore, "priced NAV must not change");
        _assertNav("after withdrawal");
        _assertAllowanceZero(A.XAUT);
        _assertAllowanceZero(A.USD1);
    }

    /// @dev Counterpart of the withdrawal: the Alpha cannot put XAUt back as collateral with the market word alone,
    ///      the collateral fuse needs the collateral word on enter.
    function testShouldRefuseAlphaSupplyingXautWithoutCollateralWord() external {
        _fund(A.XAUT, address(vault), XAUT_DONATION);
        FuseAction memory action = _actDepositCollateral(A.ID_XAUT_USD1, XAUT_DONATION);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedCollateral.selector,
                A.XAUT
            )
        );
        _execute(action);
        assertEq(uint256(_position(A.ID_XAUT_USD1).collateral), 0, "nothing supplied");
    }

    /// @dev Fact for the README: when XAUt is granted in market 7 without a price, the same withdrawal reverts on the
    ///      market 7 refresh (the vault now holds a token the middleware cannot price). Twin of the test above,
    ///      where XAUt is outside market 7 and the withdrawal passes.
    function testShouldRevertWithdrawalWhenXautIsGrantedInMarket7WithoutPrice() external {
        bytes32 market = A.ID_XAUT_USD1;
        _donateXautCollateral();

        bytes32[] memory words = new bytes32[](4);
        words[0] = PlasmaVaultConfigLib.addressToBytes32(A.BTCB);
        words[1] = PlasmaVaultConfigLib.addressToBytes32(A.WBNB);
        words[2] = PlasmaVaultConfigLib.addressToBytes32(A.SLISBNB);
        words[3] = PlasmaVaultConfigLib.addressToBytes32(A.XAUT);
        _grantMarket7(words);

        // the donation itself is still harmless: the vault holds no XAUt, market 7 reads a zero balance
        _refreshMarkets();

        FuseAction memory action = _actWithdrawCollateral(market, type(uint256).max);
        vm.expectRevert(IPriceOracleMiddleware.UnsupportedAsset.selector);
        _execute(action);

        assertEq(uint256(_position(market).collateral), XAUT_DONATION, "the revert left the donation in Moolah");
        assertEq(IERC20(A.XAUT).balanceOf(address(vault)), 0, "no token moved");
    }

    // ---
    // donated loan token
    // ---

    /// @dev `supply` of USD1 by a stranger on behalf of the vault is a deposit: the vault gets supply shares, NAV
    ///      counts the assets, the Alpha can withdraw them through our fuse.
    function testShouldCountDonatedLoanTokenSupplyAsDeposit() external {
        bytes32 market = A.ID_BTCB_USD1;
        uint256 donation = 5_000e18;
        _refreshMarkets();
        uint256 navBefore = _navVault();
        assertEq(_position(market).supplyShares, 0, "precondition: no position");

        _fund(A.USD1, DONOR, donation);
        MarketParams memory params = _params(market);
        vm.startPrank(DONOR);
        IERC20(A.USD1).approve(A.MOOLAH, donation);
        _moolah().supply(params, donation, 0, address(vault), "");
        vm.stopPrank();

        assertGt(_position(market).supplyShares, 0, "the vault got supply shares");
        assertApproxEqAbs(_assetsOf(market).supplyAssets, donation, 10, "supply assets of the donation");

        _refreshMarkets();
        assertApproxEqAbs(_navVault(), navBefore + donation, 1e6, "NAV counts the donated deposit");
        _assertNav("after loan token donation");

        // the Alpha takes it out through our fuse
        vm.expectEmit(false, false, false, false, address(vault));
        emit ListaLendingSupplyFuse.ListaLendingSupplyFuseExit(address(supplyFuse), A.USD1, market, 0);
        _execute(_actWithdraw(market, type(uint256).max));

        assertEq(_position(market).supplyShares, 0, "position cleared");
        assertApproxEqAbs(_navVault(), navBefore + donation, 1e6, "NAV unchanged by the withdrawal");
        _assertNav("after withdrawing the donation");
        _assertAllowanceZero(A.USD1);
    }

    // ---
    // helpers (local)
    // ---

    /// @dev A stranger supplies `XAUT_DONATION` of XAUt collateral on the XAUt -> USD1 market on behalf of the vault.
    function _donateXautCollateral() private {
        MarketParams memory params = _params(A.ID_XAUT_USD1);
        _fund(A.XAUT, DONOR, XAUT_DONATION);
        vm.startPrank(DONOR);
        IERC20(A.XAUT).approve(A.MOOLAH, XAUT_DONATION);
        _moolah().supplyCollateral(params, XAUT_DONATION, address(vault), "");
        vm.stopPrank();
    }
}
