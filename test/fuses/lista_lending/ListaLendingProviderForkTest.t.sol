// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {IMoolah} from "../../../contracts/fuses/lista_lending/ext/IMoolah.sol";

import {ListaLendingForkTestBase} from "./ListaLendingForkTestBase.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {IListaProviderRawTest, IListaBnbProviderNativeTest} from "./ListaLendingTestInterfaces.sol";

/// @title ListaLendingMockProvider
/// @notice Correct collateral provider mock: pulls the token from the caller, supplies it to Moolah on behalf of the
///         position owner, and on withdrawal lets only the position owner call it and pays the owner's receiver.
///         Moolah accepts it once the MANAGER registers it with `setProvider`.
contract ListaLendingMockProvider {
    using SafeERC20 for IERC20;

    address public immutable TOKEN;
    IMorpho public immutable MOOLAH;

    constructor(address token_, address moolah_) {
        TOKEN = token_;
        MOOLAH = IMorpho(moolah_);
    }

    function supplyCollateral(
        MarketParams memory marketParams_,
        uint256 assets_,
        address onBehalf_,
        bytes calldata data_
    ) external {
        IERC20(TOKEN).safeTransferFrom(msg.sender, address(this), assets_);
        IERC20(TOKEN).forceApprove(address(MOOLAH), assets_);
        MOOLAH.supplyCollateral(marketParams_, assets_, onBehalf_, data_);
    }

    function withdrawCollateral(
        MarketParams memory marketParams_,
        uint256 assets_,
        address onBehalf_,
        address receiver_
    ) external virtual {
        require(msg.sender == onBehalf_, "mock provider: not the owner");
        _withdraw(marketParams_, assets_, onBehalf_, receiver_);
    }

    function _withdraw(
        MarketParams memory marketParams_,
        uint256 assets_,
        address onBehalf_,
        address receiver_
    ) internal {
        MOOLAH.withdrawCollateral(marketParams_, assets_, onBehalf_, address(this));
        IERC20(TOKEN).safeTransfer(receiver_, assets_);
    }
}

/// @title ListaLendingMockSubstitutedProvider
/// @notice Substituted provider mock: identical to the correct one but `withdrawCollateral` has no caller check, so
///         anybody can pull the collateral of any position of the market to any receiver.
contract ListaLendingMockSubstitutedProvider is ListaLendingMockProvider {
    constructor(address token_, address moolah_) ListaLendingMockProvider(token_, moolah_) {}

    function withdrawCollateral(
        MarketParams memory marketParams_,
        uint256 assets_,
        address onBehalf_,
        address receiver_
    ) external override {
        _withdraw(marketParams_, assets_, onBehalf_, receiver_);
    }
}

/// @title ListaLendingProviderForkTest
/// @notice IL-9834 T20 (K12): slisBNB collateral through the Lista collateral provider (round trip with a WBNB
///         borrow), provider word missing, provider swapped by Lista, provider attached to a plain market, and a
///         `BNBProvider` grant by mistake. Fork block offset 13, no `vm.warp`.
contract ListaLendingProviderForkTest is ListaLendingForkTestBase {
    uint256 internal constant COLLATERAL = 10e18;
    uint256 internal constant LIQUIDITY = 20e18;
    uint256 internal constant BORROW = 1e18;
    address internal constant LENDER = address(0xBEEF01);
    address internal constant ATTACKER = address(0xBAD001);

    bytes32 internal constant TOPIC_TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant TOPIC_SUPPLY_COLLATERAL = keccak256("SupplyCollateral(bytes32,address,address,uint256)");
    bytes32 internal constant TOPIC_WITHDRAW_COLLATERAL =
        keccak256("WithdrawCollateral(bytes32,address,address,address,uint256)");
    bytes32 internal constant TOPIC_PROVIDER_DEPOSIT = keccak256("Deposit(address,uint256,uint256)");
    bytes32 internal constant TOPIC_PROVIDER_WITHDRAWAL = keccak256("Withdrawal(address,uint256)");

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 13;
    }

    /// @dev The slisBNB market, slisBNB collateral and its provider (the full grant of the provider path).
    function _market65Substrates() internal view override returns (bytes32[] memory words_) {
        words_ = new bytes32[](3);
        words_[0] = A.ID_SLISBNB_WBNB;
        words_[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        words_[2] = ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER);
    }

    // ---
    // ROUND TRIP
    // ---

    /// @dev K12: collateral in through the provider, NAV, borrow of WBNB, repay, collateral out, no allowance left.
    function testShouldRoundTripSlisBnbThroughProvider() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "provider of the market");
        _supplyLiquidity(market);
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        _refreshAndAssertNav("after funding slisBNB");

        // enter
        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseEnter(
            address(collateralFuse),
            A.SLISBNB,
            market,
            COLLATERAL
        );
        _execute(_actDepositCollateral(market, COLLATERAL));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(
            _countMoolahCollateralEvents(logs, TOPIC_SUPPLY_COLLATERAL, A.SLISBNB_PROVIDER),
            1,
            "Moolah: provider"
        );
        assertEq(_countProviderEvents(logs, TOPIC_PROVIDER_DEPOSIT), 1, "provider Deposit event");
        assertEq(_countProviderEvents(logs, TOPIC_PROVIDER_WITHDRAWAL), 0, "no provider Withdrawal on enter");
        assertEq(_position(market).collateral, COLLATERAL, "collateral booked for the vault");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), 0, "slisBNB left the vault");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertNav("after collateral through the provider");

        // fact: the auxiliary token the provider mints to the vault
        (address aux, uint256 auxMinted) = _auxiliaryMint(logs);
        assertTrue(aux != address(0) && aux != A.SLISBNB, "an auxiliary Lista token is minted to the vault");
        assertGt(auxMinted, 0, "auxiliary token amount");
        assertEq(IERC20(aux).balanceOf(address(vault)), auxMinted, "auxiliary token sits in the vault");
        _refreshAndAssertNav("after refresh with the unpriced auxiliary token");

        // borrow WBNB as the token
        uint256 wbnbBefore = IERC20(A.WBNB).balanceOf(address(vault));
        _execute(_actBorrow(market, BORROW));
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), wbnbBefore + BORROW, "borrowed WBNB received");
        assertGt(_position(market).borrowShares, 0, "borrow shares");
        _assertNoAllowance(A.WBNB, A.SLISBNB_PROVIDER);
        _assertNoAllowance(A.WBNB, A.BNB_PROVIDER);
        _assertAllowanceZero(A.WBNB);
        _assertNav("after WBNB borrow");

        // the debt blocks the collateral withdrawal, the repay opens it (twin)
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "insufficient collateral"));
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, COLLATERAL, "refused withdrawal leaves the collateral");

        // the debt is 1 wei above the borrowed amount (round up), the vault pays the difference from its own WBNB
        _fund(A.WBNB, address(vault), 1e17);
        _execute(_actRepay(market, type(uint256).max));
        assertEq(_position(market).borrowShares, 0, "repaid");
        _assertAllowanceZero(A.WBNB);
        _assertNoAllowance(A.WBNB, A.BNB_PROVIDER);
        _assertNav("after repay");

        // exit
        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            A.SLISBNB,
            market,
            COLLATERAL
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        logs = vm.getRecordedLogs();
        assertEq(
            _countMoolahCollateralEvents(logs, TOPIC_WITHDRAW_COLLATERAL, A.SLISBNB_PROVIDER),
            1,
            "Moolah: provider withdraws"
        );
        assertEq(_countProviderEvents(logs, TOPIC_PROVIDER_WITHDRAWAL), 1, "provider Withdrawal event");
        assertEq(_position(market).collateral, 0, "collateral withdrawn");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), COLLATERAL, "slisBNB back in the vault");
        assertEq(IERC20(aux).balanceOf(address(vault)), 0, "auxiliary token burned on exit");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);
        _assertNav("after collateral withdrawal");
    }

    // ---
    // PROVIDER NOT GRANTED
    // ---

    /// @dev enter: the provider word is missing -> `UnsupportedProvider`; twin: with the word the same enter passes.
    function testShouldRefuseEnter_WhenProviderWordNotGranted_ThenAllowWithWord() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        bytes32[] memory noProvider = new bytes32[](2);
        noProvider[0] = market;
        noProvider[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        _grantMarket65(noProvider);
        _fund(A.SLISBNB, address(vault), COLLATERAL);

        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                A.SLISBNB_PROVIDER
            )
        );
        _execute(_actDepositCollateral(market, COLLATERAL));
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), COLLATERAL, "slisBNB stays in the vault");
        assertEq(_position(market).collateral, 0, "no collateral booked");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);

        _grantMarket65(_market65Substrates());
        _execute(_actDepositCollateral(market, COLLATERAL));
        assertEq(_position(market).collateral, COLLATERAL, "twin: collateral booked with the provider word");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);
        _assertNav("after twin enter");
    }

    /// @dev exit: the provider word is missing -> `UnsupportedProvider`; twin: market word plus provider word only
    ///      (no collateral word) is enough.
    function testShouldRefuseExit_WhenProviderWordNotGranted_ThenAllowWithWord() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        _execute(_actDepositCollateral(market, COLLATERAL));

        bytes32[] memory noProvider = new bytes32[](2);
        noProvider[0] = market;
        noProvider[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        _grantMarket65(noProvider);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                A.SLISBNB_PROVIDER
            )
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, COLLATERAL, "collateral stays");

        bytes32[] memory exitOnly = new bytes32[](2);
        exitOnly[0] = market;
        exitOnly[1] = ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER);
        _grantMarket65(exitOnly);
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "twin: withdrawn with the market and provider words");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), COLLATERAL, "slisBNB back in the vault");
        _assertAllowanceZero(A.SLISBNB);
    }

    // ---
    // PROVIDER SWAPPED OR ATTACHED BY LISTA
    // ---

    /// @dev Lista swaps the provider of the slisBNB market: enter and exit carry the new address in the error; twin:
    ///      restoring the real provider reopens both.
    function testShouldRefuseEnterAndExit_WhenListaSwapsProvider_ThenAllowAfterRestore() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        _fund(A.SLISBNB, address(vault), 2 * COLLATERAL);
        _execute(_actDepositCollateral(market, COLLATERAL));

        ListaLendingMockProvider swapped = new ListaLendingMockProvider(A.SLISBNB, A.MOOLAH);
        _swapProvider(market, A.SLISBNB_PROVIDER, address(swapped));
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), address(swapped), "provider swapped in Lista");

        bytes memory refusal = abi.encodeWithSelector(
            ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
            address(swapped)
        );
        vm.expectRevert(refusal);
        _execute(_actDepositCollateral(market, COLLATERAL));
        vm.expectRevert(refusal);
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, COLLATERAL, "refusals leave the position");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), COLLATERAL, "refusals leave the idle slisBNB");
        _assertNoAllowance(A.SLISBNB, address(swapped));
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);

        _swapProvider(market, address(swapped), A.SLISBNB_PROVIDER);
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "provider restored");
        _execute(_actDepositCollateral(market, COLLATERAL));
        assertEq(_position(market).collateral, 2 * COLLATERAL, "twin: enter passes with the real provider");
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "twin: exit passes with the real provider");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);
    }

    /// @dev Lista attaches a provider to a plain market where the vault holds collateral: exit is refused until the
    ///      atomist grants the provider word, then it works through the provider.
    function testShouldRefuseExit_UntilWordGranted_WhenListaAttachesProviderToPlainMarket() external {
        bytes32 market = A.ID_BTCB_USD1;
        bytes32[] memory words = new bytes32[](2);
        words[0] = market;
        words[1] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        _grantMarket65(words);
        uint256 collateral = 1e18;
        _fund(A.BTCB, address(vault), collateral);
        _execute(_actDepositCollateral(market, collateral));
        assertEq(_position(market).collateral, collateral, "direct collateral booked");
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.BTCB), address(0), "plain market");

        ListaLendingMockProvider attached = new ListaLendingMockProvider(A.BTCB, A.MOOLAH);
        _setProvider(market, address(attached), true);
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.BTCB), address(attached), "provider attached");

        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                address(attached)
            )
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, collateral, "refused exit leaves the collateral");

        bytes32[] memory granted = new bytes32[](3);
        granted[0] = words[0];
        granted[1] = words[1];
        granted[2] = ListaLendingSubstrateLib.encodeProvider(address(attached));
        _grantMarket65(granted);
        vm.recordLogs();
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(
            _countMoolahCollateralEvents(logs, TOPIC_WITHDRAW_COLLATERAL, address(attached)),
            1,
            "Moolah: the attached provider withdraws"
        );
        assertEq(_position(market).collateral, 0, "twin: withdrawn after the grant");
        assertEq(IERC20(A.BTCB).balanceOf(address(vault)), collateral, "BTCB back in the vault");
        _assertAllowanceZero(A.BTCB);
        _assertNoAllowance(A.BTCB, address(attached));
    }

    /// @dev Fact from the research (trust of D-003): a provider substituted by Lista withdraws the collateral of a
    ///      vault without debt, with no vault action and no grant at all. The real provider refuses a stranger.
    function testShouldLetSubstitutedProviderWithdrawVaultCollateral_WhileRealProviderRefusesStranger() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        _execute(_actDepositCollateral(market, COLLATERAL));
        MarketParams memory params = _params(market);

        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "not provider"));
        IMorpho(A.MOOLAH).withdrawCollateral(params, COLLATERAL, address(vault), ATTACKER);
        assertEq(_position(market).collateral, COLLATERAL, "Moolah refuses a stranger");

        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "unauthorized sender"));
        IListaProviderRawTest(A.SLISBNB_PROVIDER).withdrawCollateral(params, COLLATERAL, address(vault), ATTACKER);
        assertEq(_position(market).collateral, COLLATERAL, "the real provider refuses a stranger");

        ListaLendingMockSubstitutedProvider evil = new ListaLendingMockSubstitutedProvider(A.SLISBNB, A.MOOLAH);
        _swapProvider(market, A.SLISBNB_PROVIDER, address(evil));
        vm.prank(ATTACKER);
        evil.withdrawCollateral(params, COLLATERAL, address(vault), ATTACKER);
        assertEq(_position(market).collateral, 0, "the vault collateral is gone");
        assertEq(IERC20(A.SLISBNB).balanceOf(ATTACKER), COLLATERAL, "the stranger holds the collateral");
    }

    // ---
    // BNBPROVIDER GRANTED BY MISTAKE
    // ---

    /// @dev `BNBProvider` is not supported even with its word: enter reverts with empty data and leaves no allowance,
    ///      exit reverts because the provider pays native BNB to a vault without `receive`.
    function testShouldRevertEnterAndExit_WhenBnbProviderGrantedByMistake() external {
        bytes32 market = A.ID_BNB_USD1;
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.WBNB), A.BNB_PROVIDER, "BNBProvider of the market");
        bytes32[] memory words = new bytes32[](3);
        words[0] = market;
        words[1] = ListaLendingSubstrateLib.encodeCollateral(A.WBNB);
        words[2] = ListaLendingSubstrateLib.encodeProvider(A.BNB_PROVIDER);
        _grantMarket65(words);

        // enter: WBNB in the vault, the provider has no (MarketParams,uint256,address,bytes) function
        _fund(A.WBNB, address(vault), 1e18);
        vm.expectRevert(abi.encodeWithSignature("FailedInnerCall()"));
        _execute(_actDepositCollateral(market, 1e18));
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), 1e18, "WBNB stays in the vault");
        assertEq(_position(market).collateral, 0, "no collateral booked");
        _assertNoAllowance(A.WBNB, A.BNB_PROVIDER);
        _assertAllowanceZero(A.WBNB);

        // exit: collateral donated through BNBProvider with native BNB
        vm.deal(LENDER, 2e18);
        vm.prank(LENDER);
        IListaBnbProviderNativeTest(A.BNB_PROVIDER).supplyCollateral{value: 1e18}(_params(market), address(vault), "");
        uint256 donated = _position(market).collateral;
        assertGt(donated, 0, "native BNB donated as collateral");
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "transfer failed"));
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, donated, "the donated collateral cannot be withdrawn by the fuse");
        _assertNoAllowance(A.WBNB, A.BNB_PROVIDER);

        // twin: without the provider word the refusal is the fuse error, not a provider revert
        bytes32[] memory noProvider = new bytes32[](2);
        noProvider[0] = words[0];
        noProvider[1] = words[1];
        _grantMarket65(noProvider);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                A.BNB_PROVIDER
            )
        );
        _execute(_actWithdrawCollateral(market, type(uint256).max));
    }

    // ---
    // PROVIDER READ ONLY AFTER THE TRIM (T19 rule)
    // ---

    /// @dev The provider word is missing on a provider market, yet an enter with amount zero, an enter with an empty
    ///      vault balance, an exit with zero amount and an exit without collateral all return without reverting:
    ///      the provider is read only after the amount is trimmed to something above zero. Twins: with idle slisBNB
    ///      the same enter, and with collateral the same exit, refuse with `UnsupportedProvider`; with the provider
    ///      word an oversized amount is trimmed to the vault balance and to the position collateral.
    function testShouldReturnWithoutProviderRead_WhenTrimmedAmountIsZero_ThenRefuseOrClampWhenPositive() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        bytes32[] memory noProvider = new bytes32[](2);
        noProvider[0] = market;
        noProvider[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        _grantMarket65(noProvider);

        // zero returns: no provider word is needed and nothing moves
        _execute(_actDepositCollateral(market, 0));
        _execute(_actDepositCollateral(market, COLLATERAL));
        _execute(_actWithdrawCollateral(market, 0));
        _execute(_actWithdrawCollateral(market, type(uint256).max));
        assertEq(_position(market).collateral, 0, "no collateral booked by zero returns");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), 0, "vault balance untouched");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);

        // twin enter: a positive trimmed amount reads the provider and is refused without the word
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                A.SLISBNB_PROVIDER
            )
        );
        _execute(_actDepositCollateral(market, 3 * COLLATERAL));

        // with the word the oversized amount is trimmed to the vault balance
        _grantMarket65(_market65Substrates());
        _execute(_actDepositCollateral(market, 3 * COLLATERAL));
        assertEq(_position(market).collateral, COLLATERAL, "enter trimmed to the vault balance");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), 0, "the whole balance went in");

        // twin exit: with collateral and without the word the exit is refused
        _grantMarket65(noProvider);
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingCollateralFuse.ListaLendingCollateralFuseUnsupportedProvider.selector,
                A.SLISBNB_PROVIDER
            )
        );
        _execute(_actWithdrawCollateral(market, 3 * COLLATERAL));
        assertEq(_position(market).collateral, COLLATERAL, "refused exit leaves the collateral");

        // with the word the oversized exit is trimmed to the position collateral
        _grantMarket65(_market65Substrates());
        _execute(_actWithdrawCollateral(market, 3 * COLLATERAL));
        assertEq(_position(market).collateral, 0, "exit trimmed to the position collateral");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), COLLATERAL, "the collateral is back in the vault");
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);
    }

    // ---
    // BORROW AND REPAY DO NOT NEED THE PROVIDER WORD (C-007 part 2)
    // ---

    /// @dev The README grant matrix: borrow and repay need the market word and the collateral word only. Collateral is
    ///      supplied through the provider with the full list, then the list is re-granted without the provider word
    ///      (precondition asserted), and the vault borrows 1 WBNB and repays the whole debt.
    function testShouldBorrowAndRepay_WhenProviderWordNotGranted() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        assertEq(IMoolah(A.MOOLAH).providers(_id(market), A.SLISBNB), A.SLISBNB_PROVIDER, "provider of the market");
        _supplyLiquidity(market);
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        vm.recordLogs();
        _execute(_actDepositCollateral(market, COLLATERAL));
        Vm.Log[] memory enterLogs = vm.getRecordedLogs();
        assertEq(
            _countMoolahCollateralEvents(enterLogs, TOPIC_SUPPLY_COLLATERAL, A.SLISBNB_PROVIDER),
            1,
            "Moolah: collateral entered through the provider"
        );
        assertEq(_position(market).collateral, COLLATERAL, "collateral through the provider");

        bytes32[] memory noProvider = new bytes32[](2);
        noProvider[0] = market;
        noProvider[1] = ListaLendingSubstrateLib.encodeCollateral(A.SLISBNB);
        _grantMarket65(noProvider);
        assertFalse(
            IPlasmaVaultGovernance(address(vault)).isMarketSubstrateGranted(
                LISTA_LENDING_MARKET_ID,
                ListaLendingSubstrateLib.encodeProvider(A.SLISBNB_PROVIDER)
            ),
            "the provider word is not granted"
        );

        // borrow
        uint256 wbnbBefore = IERC20(A.WBNB).balanceOf(address(vault));
        vm.recordLogs();
        _execute(_actBorrow(market, BORROW));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 shares = _position(market).borrowShares;
        assertGt(shares, 0, "debt shares");
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) &&
                logs[i].topics[0] == ListaLendingBorrowFuse.ListaLendingBorrowFuseEnter.selector
            ) {
                (address version, bytes32 eventMarket, uint256 assets, uint256 eventShares) = abi.decode(
                    logs[i].data,
                    (address, bytes32, uint256, uint256)
                );
                assertEq(version, address(borrowFuse), "event version");
                assertEq(eventMarket, market, "event market");
                assertEq(assets, BORROW, "event assets");
                assertEq(eventShares, shares, "event shares");
                found = true;
            }
        }
        assertTrue(found, "borrow event emitted");
        assertEq(IERC20(A.WBNB).balanceOf(address(vault)), wbnbBefore + BORROW, "WBNB grew by exactly the borrow");
        _assertNoAllowance(A.WBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.WBNB);
        _assertNav("after borrow without the provider word");

        // repay in full (the debt is a little above the borrowed amount, the vault pays the difference)
        _fund(A.WBNB, address(vault), 1e17);
        _execute(_actRepay(market, type(uint256).max));
        assertEq(_position(market).borrowShares, 0, "debt shares are zero after the repay");
        assertEq(_position(market).collateral, COLLATERAL, "the collateral is untouched");
        _assertAllowanceZero(A.WBNB);
        _assertNoAllowance(A.WBNB, A.SLISBNB_PROVIDER);
        _assertNav("after repay without the provider word");
    }

    // ---
    // PARTIAL COLLATERAL WITHDRAWAL (C-006)
    // ---

    /// @dev 10 slisBNB without debt, exit of 2: exactly 8 stays in the position, the vault receives exactly 2, the
    ///      event carries 2, and the provider (not the vault) is the Moolah caller.
    function testShouldWithdrawPartOfCollateralThroughProvider() external {
        bytes32 market = A.ID_SLISBNB_WBNB;
        uint256 part = 2e18;
        _fund(A.SLISBNB, address(vault), COLLATERAL);
        _execute(_actDepositCollateral(market, COLLATERAL));
        assertEq(_position(market).collateral, COLLATERAL, "collateral booked");
        assertEq(_position(market).borrowShares, 0, "no debt");

        vm.recordLogs();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ListaLendingCollateralFuse.ListaLendingCollateralFuseExit(
            address(collateralFuse),
            A.SLISBNB,
            market,
            part
        );
        _execute(_actWithdrawCollateral(market, part));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_position(market).collateral, COLLATERAL - part, "exactly 8 slisBNB stays");
        assertEq(IERC20(A.SLISBNB).balanceOf(address(vault)), part, "the vault receives exactly 2 slisBNB");
        assertEq(
            _countMoolahCollateralEvents(logs, TOPIC_WITHDRAW_COLLATERAL, A.SLISBNB_PROVIDER),
            1,
            "Moolah: one withdrawal by the provider"
        );
        _assertNoAllowance(A.SLISBNB, A.SLISBNB_PROVIDER);
        _assertAllowanceZero(A.SLISBNB);
        _assertNav("after partial collateral withdrawal");
    }

    // ---
    // HELPERS
    // ---

    function _supplyLiquidity(bytes32 market_) private {
        _fund(A.WBNB, LENDER, LIQUIDITY);
        vm.startPrank(LENDER);
        IERC20(A.WBNB).approve(A.MOOLAH, LIQUIDITY);
        _moolah().supply(_params(market_), LIQUIDITY, 0, LENDER, "");
        vm.stopPrank();
    }

    /// @dev Moolah refuses `setProvider(.., true)` while a provider is set ("already set"): a swap is remove + add.
    function _swapProvider(bytes32 market_, address oldProvider_, address newProvider_) private {
        _setProvider(market_, oldProvider_, false);
        _setProvider(market_, newProvider_, true);
    }

    function _assertNoAllowance(address token_, address spender_) private view {
        assertEq(IERC20(token_).allowance(address(vault), spender_), 0, "allowance(vault, spender) must be zero");
    }

    /// @dev Counts Moolah collateral events of the topic whose caller is `caller_`. SupplyCollateral has the caller
    ///      in topic 2; WithdrawCollateral has it in the first data word.
    function _countMoolahCollateralEvents(
        Vm.Log[] memory logs_,
        bytes32 topic0_,
        address caller_
    ) private pure returns (uint256 count_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter != A.MOOLAH || logs_[i].topics[0] != topic0_) {
                continue;
            }
            address caller = topic0_ == TOPIC_SUPPLY_COLLATERAL
                ? address(uint160(uint256(logs_[i].topics[2])))
                : address(uint160(uint256(bytes32(logs_[i].data))));
            if (caller == caller_) {
                ++count_;
            }
        }
    }

    /// @dev Counts events of the slisBNB provider with the topic whose account (topic 1) is the vault.
    function _countProviderEvents(Vm.Log[] memory logs_, bytes32 topic0_) private view returns (uint256 count_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == A.SLISBNB_PROVIDER &&
                logs_[i].topics[0] == topic0_ &&
                address(uint160(uint256(logs_[i].topics[1]))) == address(vault)
            ) {
                ++count_;
            }
        }
    }

    /// @dev The one token minted (Transfer from zero) to the vault in `logs_`.
    function _auxiliaryMint(Vm.Log[] memory logs_) private view returns (address token_, uint256 amount_) {
        uint256 count;
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].topics[0] == TOPIC_TRANSFER &&
                logs_[i].topics.length == 3 &&
                logs_[i].topics[1] == bytes32(0) &&
                address(uint160(uint256(logs_[i].topics[2]))) == address(vault)
            ) {
                token_ = logs_[i].emitter;
                amount_ = abi.decode(logs_[i].data, (uint256));
                ++count;
            }
        }
        assertEq(count, 1, "exactly one token is minted to the vault");
    }
}
