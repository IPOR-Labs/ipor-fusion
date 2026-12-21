// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {ZeroBalanceFuse} from "../../../contracts/fuses/ZeroBalanceFuse.sol";
import {CallbackHandlerMoolah} from "../../../contracts/handlers/callbacks/CallbackHandlerMoolah.sol";
import {
    ListaLendingFlashLoanFuse,
    ListaLendingFlashLoanFuseEnterData
} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";

/// @notice Test-only counterparty of `VenusTestSwapFuse`: holds the token the vault buys
contract VenusTestSwapDesk {
    using SafeERC20 for IERC20;

    function pay(address token_, uint256 amount_) external {
        IERC20(token_).safeTransfer(msg.sender, amount_);
    }
}

/// @notice Test-only swap at a rate given by the caller: the vault sends `amountIn` of `tokenIn` to the desk and
///         receives `amountOut` of `tokenOut`. It stands in for a DEX fuse, which is not what this suite tests.
contract VenusTestSwapFuse {
    using SafeERC20 for IERC20;

    address public immutable VERSION;
    uint256 public immutable MARKET_ID;
    VenusTestSwapDesk public immutable DESK;

    constructor(VenusTestSwapDesk desk_) {
        VERSION = address(this);
        MARKET_ID = IporFusionMarkets.ERC20_VAULT_BALANCE;
        DESK = desk_;
    }

    function enter(address tokenIn_, uint256 amountIn_, address tokenOut_, uint256 amountOut_) external {
        IERC20(tokenIn_).safeTransfer(address(DESK), amountIn_);
        DESK.pay(tokenOut_, amountOut_);
    }
}

/// @title VenusDeleverageForkTest
/// @notice IL-9860: how a leveraged position is unwound once its health factor is below the minimum of the fuses.
///         The health factor of top-level actions is checked once, at the end of `execute`, and an `execute` that ends
///         below the minimum is accepted when the account is not worse off than at its first health-lowering action.
///         The usual sequence "withdraw collateral, sell, repay" therefore works below the minimum. Inside a flash
///         loan callback each health-lowering action is checked right after it runs, so a flash loan from Lista
///         Lending (Moolah) on the same fork works in the order: flash loan the debt asset, repay Venus, withdraw the
///         collateral, sell it, let Moolah pull the loan back.
/// @dev Position: BTCB collateral worth 250,000 USD, USDT debt 150,000 (health factor 0.80 * 250 / 150 = 1.33), no idle
///      USDT in the vault. BTCB then loses 15% for Venus and for the vault: health factor 0.80 * 212.5 / 150 = 1.13,
///      below the minimum 1.15 and above the liquidation point 1.00. The swap is a test fuse at the new price less
///      0.3%; a real DEX fuse is out of scope here.
/// @dev Oracle entries Venus reads (traced on the pinned fork for `getAccountLiquidity` and `redeemUnderlying`): the
///      account liquidity reads `getUnderlyingPrice(vToken)` of every entered market; the redeem also reads
///      `getPrice(underlying)` of the redeemed market (and of the borrowed one) while it updates the protection state.
///      Both BTCB entries of `comptroller.oracle()` are mocked; the USDT entries stay the real ones.
contract VenusDeleverageForkTest is VenusForkTestBase {
    address private constant MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;
    uint256 private constant FLASH_MARKET = IporFusionMarkets.LISTA_LENDING_FLASH_LOAN;

    uint256 private constant MIN_HF = 1.15e18;
    uint256 private constant COLLATERAL_USD = 250_000e18;
    uint256 private constant DEBT_USDT = 150_000e18;
    /// @dev Price of BTCB after the drop, as a share of the fork price
    uint256 private constant DROP = 85;

    ListaLendingFlashLoanFuse private _flashLoanFuse;
    VenusTestSwapFuse private _swapFuse;
    VenusTestSwapDesk private _desk;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 55;
    }

    function setUp() public override {
        super.setUp();
        assertEq(_minHealthFactor(), MIN_HF, "minimum of the test base");

        _desk = new VenusTestSwapDesk();
        _swapFuse = new VenusTestSwapFuse(_desk);
        deal(C.USDT, address(_desk), 1_000_000e18);
        _flashLoanFuse = new ListaLendingFlashLoanFuse(FLASH_MARKET, MOOLAH);
        ZeroBalanceFuse flashBalanceFuse = new ZeroBalanceFuse(FLASH_MARKET);
        CallbackHandlerMoolah handler = new CallbackHandlerMoolah();

        IPlasmaVaultGovernance gov = IPlasmaVaultGovernance(address(vault));
        address[] memory fuses = new address[](2);
        fuses[0] = address(_flashLoanFuse);
        fuses[1] = address(_swapFuse);
        bytes32[] memory flashTokens = new bytes32[](1);
        flashTokens[0] = _b(C.USDT);
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = FLASH_MARKET;
        uint256[][] memory dependencies = new uint256[][](1);
        dependencies[0] = new uint256[](1);
        dependencies[0][0] = ERC20_MARKET;

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.addBalanceFuse(FLASH_MARKET, address(flashBalanceFuse));
        gov.grantMarketSubstrates(FLASH_MARKET, flashTokens);
        gov.updateDependencyBalanceGraphs(marketIds, dependencies);
        gov.updateCallbackHandler(address(handler), MOOLAH, CallbackHandlerMoolah.onMoolahFlashLoan.selector);
        vm.stopPrank();

        // the leveraged position: every USDT of the vault (deposit and loan) has become BTCB collateral
        uint256 btcb = (COLLATERAL_USD * 1e18) / _venusPrice(C.V_BTC);
        deal(C.BTCB, address(vault), btcb);
        _supply(C.BTCB, btcb);
        _enable(C.V_BTC);
        _borrow(C.USDT, DEBT_USDT);
        deal(C.USDT, address(vault), 0);
        assertGe(_healthFactor(), 1.3e18, "healthy before the price move");

        // BTCB loses 15%, for Venus (oracle) and for the vault (middleware)
        uint256 venusBtcPrice = _venusPrice(C.V_BTC);
        vm.mockCall(
            _venusOracle(),
            abi.encodeWithSignature("getUnderlyingPrice(address)", C.V_BTC),
            abi.encode((venusBtcPrice * DROP) / 100)
        );
        // the redeem path of Venus also reads the plain price of the underlying (protection state update)
        vm.mockCall(
            _venusOracle(),
            abi.encodeWithSignature("getPrice(address)", C.BTCB),
            abi.encode((venusBtcPrice * DROP) / 100)
        );
        _setVaultPrice(C.BTCB, (venusBtcPrice * DROP) / 100 / 1e10);
        _refresh();
        assertLt(_healthFactor(), MIN_HF, "below the minimum after the price move");
        assertGt(_healthFactor(), 1.1e18, "far from the liquidation point");
    }

    /// @notice The usual unwind in one `execute`: withdraw collateral, sell it, repay. The amount is within what Venus
    ///         allows. The account ends below the minimum but with a higher health factor than it started with, so
    ///         the end-of-execute check accepts it.
    function testWithdrawSwapRepayInOneExecuteRaisesTheHealthFactorBelowTheMinimum() public {
        uint256 repay = 5_000e18;
        uint256 btcb = _btcbFor(repay);

        // Venus after the price move, against a figure computed from the account snapshots and the oracle
        (uint256 liquidity, uint256 shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "no shortfall");
        assertApproxEqAbs(liquidity, _independentLiquidity(), 1e9, "Venus liquidity equals the independent figure");
        // 0.80 * 212,500 - 150,000 (the USDT price of the fork is about 1 USD)
        assertApproxEqRel(liquidity, 20_000e18, 0.01e18, "about 20,000 USD of liquidity");

        // the amount is at most the venue-permitted headroom: liquidity / collateral factor, in USD
        (, uint256 collateralFactor, , , , , ) = COMPTROLLER.markets(C.V_BTC);
        uint256 headroomUsd = (liquidity * 1e18) / collateralFactor;
        uint256 withdrawnUsd = (btcb * _venusPrice(C.V_BTC)) / 1e18;
        assertLe(withdrawnUsd, headroomUsd, "within the venue headroom");
        assertGt(withdrawnUsd, headroomUsd / 10, "a meaningful part of the headroom");

        // Venus alone accepts a direct redeem of that amount
        assertTrue(_venusRedeemAccepted(btcb), "direct venue redeem accepted");

        uint256 healthFactorBefore = _healthFactor();
        uint256 debtBefore = _debt(C.V_USDT);

        FuseAction[] memory actions = new FuseAction[](3);
        actions[0] = _withdrawAction(C.BTCB, btcb);
        actions[1] = _swapAction(btcb, repay);
        actions[2] = _repayAction(C.USDT, repay);
        _exec(actions);

        assertApproxEqAbs(_debt(C.V_USDT), debtBefore - repay, 1e15, "debt repaid");
        uint256 healthFactorAfter = _healthFactor();
        assertGt(healthFactorAfter, healthFactorBefore, "health factor is higher");
        assertLt(healthFactorAfter, MIN_HF, "still below the minimum");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "swap proceeds repaid the debt");
        assertEq(IERC20(C.BTCB).balanceOf(address(vault)), 0, "no BTCB left idle");
    }

    /// @notice A withdrawal alone is accepted by Venus but ends below the minimum with a lower health factor: the
    ///         refusal comes at the end of `execute`, with the position of that moment in the revert data
    function testWithdrawAloneBelowTheMinimumRevertsAtTheEndOfExecute() public {
        uint256 btcb = _btcbFor(5_000e18);
        assertTrue(_venusRedeemAccepted(btcb), "Venus alone would accept it");
        (uint256 debtUsd, uint256 liquidityUsd) = _venusAfter(0, btcb);

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _withdrawAction(C.BTCB, btcb);
        _execExpectRevertData(
            actions,
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd,
                liquidityUsd,
                MIN_HF
            )
        );

        // even the smallest withdrawal lowers the health factor of an account that is below the minimum
        FuseAction[] memory one = new FuseAction[](1);
        one[0] = _withdrawAction(C.BTCB, 1e12);
        (debtUsd, liquidityUsd) = _venusAfter(0, 1e12);
        _execExpectRevertData(
            one,
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd,
                liquidityUsd,
                MIN_HF
            )
        );
    }

    /// @notice A flash loan of the debt asset, with repay, withdraw and sell in its callback, ends above the minimum
    function testFlashLoanDeleverageRestoresTheHealthFactor() public {
        uint256 repay = 40_000e18;
        uint256 btcb = _btcbFor(repay);
        uint256 debtBefore = _debt(C.V_USDT);
        uint256 collateralBefore = _supplied(C.V_BTC);
        uint256 navBefore = vault.totalAssets();
        uint256 moolahBefore = IERC20(C.USDT).balanceOf(MOOLAH);

        _exec(_flashLoanAction(repay, btcb));

        assertApproxEqAbs(_debt(C.V_USDT), debtBefore - repay, 1e15, "debt repaid with the flash loan");
        assertApproxEqAbs(_supplied(C.V_BTC), collateralBefore - btcb, 1e10, "collateral sold");
        assertEq(IERC20(C.USDT).balanceOf(MOOLAH), moolahBefore, "flash loan returned in full, no fee");
        assertEq(IERC20(C.USDT).allowance(address(vault), MOOLAH), 0, "no allowance left for Moolah");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "swap proceeds went to the repayment of the loan");
        assertEq(IERC20(C.BTCB).balanceOf(address(vault)), 0, "no BTCB left idle");
        // 0.80 * (212,500 - 40,120) / (150,000 - 40,000) = 1.25
        assertGe(_healthFactor(), 1.24e18, "health factor back above the minimum");
        // the unwind costs what the swap costs and nothing else: the BTCB sold, valued in USDT at the vault's prices,
        // minus the USDT received for it (0.3% spread plus the USDT price the test swap ignores, about 170 USDT)
        uint256 swapCost = (btcb * _price(C.BTCB)) / _price(C.USDT) - repay;
        assertLt(swapCost, 250e18, "swap cost is small");
        assertApproxEqAbs(navBefore - vault.totalAssets(), swapCost, 1e18, "NAV fell by the swap cost only");
    }

    /// @notice The flash loan must be large enough for the collateral that is withdrawn: here 20,000 USD of BTCB is
    ///         withdrawn after the repay, which needs a loan of about 16,100 USDT to end at the minimum. A loan of
    ///         5,000 leaves the account below the minimum and lower than after the repay, so the withdrawal is refused
    ///         inside the callback, right after it runs.
    function testFlashLoanSmallerThanNeededIsRefused() public {
        uint256 withdrawBtcb = _btcbFor(20_000e18);

        uint256 loan = 5_000e18;
        (uint256 debtUsd, uint256 liquidityUsd) = _venusAfter(loan, withdrawBtcb);
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _flashLoanActionWithdrawing(loan, withdrawBtcb);
        _execExpectRevertData(
            actions,
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd,
                liquidityUsd,
                MIN_HF
            )
        );

        loan = 17_000e18;
        _exec(_flashLoanActionWithdrawing(loan, withdrawBtcb));
        assertGe(_healthFactor(), MIN_HF, "17,000 is enough");
    }

    /// @notice A withdrawal inside the flash loan callback is checked right after it runs, on every vault build: a
    ///         repay placed after the callback does not count. Below the minimum the withdrawal lowers the health
    ///         factor, so `execute` reverts inside the callback with the position right after the withdrawal, with and
    ///         without the later repay. The same steps as top-level actions stay open
    ///         (`testWithdrawSwapRepayInOneExecuteRaisesTheHealthFactorBelowTheMinimum`), and so does the order repay,
    ///         withdraw, sell inside the callback (`testFlashLoanDeleverageRestoresTheHealthFactor`).
    function testCallbackWithdrawalIsCheckedRightAfterItRuns() public {
        uint256 loan = 1_000e18;
        uint256 sold = 5_000e18;
        uint256 btcb = _btcbFor(sold);

        FuseAction[] memory callback = new FuseAction[](2);
        callback[0] = _withdrawAction(C.BTCB, btcb);
        callback[1] = _swapAction(btcb, sold);

        // the position right after the withdrawal in the callback (the swap and the loan do not touch Venus)
        (uint256 debtUsd, uint256 liquidityUsd) = _venusAfter(0, btcb);
        bytes memory tooLow = abi.encodeWithSelector(
            MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
            debtUsd,
            liquidityUsd,
            MIN_HF
        );
        uint256 debtBefore = _debt(C.V_USDT);
        uint256 collateralBefore = _supplied(C.V_BTC);

        // nothing repays the debt
        FuseAction[] memory withoutRepay = new FuseAction[](1);
        withoutRepay[0] = _flashLoanActionWithCallback(loan, callback);
        _execExpectRevertData(withoutRepay, tooLow);

        // a repay with the proceeds after the callback would end higher, but the withdrawal is refused before it
        FuseAction[] memory withRepay = new FuseAction[](2);
        withRepay[0] = _flashLoanActionWithCallback(loan, callback);
        withRepay[1] = _repayAction(C.USDT, sold);
        _execExpectRevertData(withRepay, tooLow);

        assertEq(_debt(C.V_USDT), debtBefore, "debt unchanged");
        assertEq(_supplied(C.V_BTC), collateralBefore, "collateral unchanged");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev BTCB that sells for exactly `usdt_` at the new price less 0.3%
    function _btcbFor(uint256 usdt_) private view returns (uint256) {
        return (usdt_ * 1e18 * 1000) / (_venusPrice(C.V_BTC) * 997) + 1;
    }

    function _swapAction(uint256 btcb_, uint256 usdt_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: address(_swapFuse),
                data: abi.encodeCall(VenusTestSwapFuse.enter, (C.BTCB, btcb_, C.USDT, usdt_))
            });
    }

    /// @dev Flash loan of `usdt_`: repay Venus, withdraw `btcb_`, sell the same `btcb_` for `usdt_`
    function _flashLoanAction(uint256 usdt_, uint256 btcb_) private view returns (FuseAction memory) {
        FuseAction[] memory callback = new FuseAction[](3);
        callback[0] = _repayAction(C.USDT, usdt_);
        callback[1] = _withdrawAction(C.BTCB, btcb_);
        callback[2] = _swapAction(btcb_, usdt_);
        return _flashLoanActionWithCallback(usdt_, callback);
    }

    /// @dev Flash loan of `usdt_`: repay Venus with it, withdraw `withdrawBtcb_`, sell only the part that pays the loan
    function _flashLoanActionWithdrawing(
        uint256 usdt_,
        uint256 withdrawBtcb_
    ) private view returns (FuseAction memory) {
        FuseAction[] memory callback = new FuseAction[](3);
        callback[0] = _repayAction(C.USDT, usdt_);
        callback[1] = _withdrawAction(C.BTCB, withdrawBtcb_);
        callback[2] = _swapAction(_btcbFor(usdt_), usdt_);
        return _flashLoanActionWithCallback(usdt_, callback);
    }

    function _flashLoanActionWithCallback(
        uint256 usdt_,
        FuseAction[] memory callback_
    ) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: address(_flashLoanFuse),
                data: abi.encodeCall(
                    ListaLendingFlashLoanFuse.enter,
                    (ListaLendingFlashLoanFuseEnterData(C.USDT, usdt_, abi.encode(callback_)))
                )
            });
    }

    /// @dev Whether Venus accepts a direct redeem of `btcb_` by the vault (state is restored)
    function _venusRedeemAccepted(uint256 btcb_) private returns (bool accepted_) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(address(vault));
        (bool ok, bytes memory data) = C.V_BTC.call(abi.encodeWithSignature("redeemUnderlying(uint256)", btcb_));
        accepted_ = ok && abi.decode(data, (uint256)) == 0;
        vm.revertToState(snapshot);
    }

    /// @dev Debt (USD, WAD) and liquidity of the vault account at Venus after a direct repay of `repayUsdt_` and a
    ///      direct redeem of `withdrawBtcb_` (state is restored). These are the figures of the revert data of the fuse.
    function _venusAfter(
        uint256 repayUsdt_,
        uint256 withdrawBtcb_
    ) private returns (uint256 debtUsd_, uint256 liquidityUsd_) {
        uint256 snapshot = vm.snapshotState();
        vm.startPrank(address(vault));
        if (repayUsdt_ != 0) {
            deal(C.USDT, address(vault), repayUsdt_);
            IERC20(C.USDT).approve(C.V_USDT, repayUsdt_);
            (bool repaid, bytes memory repayData) = C.V_USDT.call(
                abi.encodeWithSignature("repayBorrow(uint256)", repayUsdt_)
            );
            assertTrue(repaid && abi.decode(repayData, (uint256)) == 0, "direct repay");
        }
        (bool redeemed, bytes memory redeemData) = C.V_BTC.call(
            abi.encodeWithSignature("redeemUnderlying(uint256)", withdrawBtcb_)
        );
        assertTrue(redeemed && abi.decode(redeemData, (uint256)) == 0, "direct redeem");
        vm.stopPrank();
        (debtUsd_, ) = _position();
        (liquidityUsd_, ) = _accountLiquidity();
        vm.revertToState(snapshot);
    }

    /// @dev Weighted collateral minus debt in USD (WAD), from the account snapshot of every entered market, the
    ///      collateral factor and the oracle price, without `getAccountLiquidity`
    function _independentLiquidity() private returns (uint256) {
        address[] memory entered = COMPTROLLER.getAssetsIn(address(vault));
        uint256 weighted;
        uint256 debt;
        for (uint256 i; i < entered.length; ++i) {
            IVenusVToken v = IVenusVToken(entered[i]);
            v.accrueInterest();
            (, uint256 vTokens, uint256 borrow, uint256 rate) = v.getAccountSnapshot(address(vault));
            (, uint256 collateralFactor, , , , , ) = COMPTROLLER.markets(entered[i]);
            uint256 price = _venusPrice(entered[i]);
            weighted += (((((vTokens * rate) / 1e18) * collateralFactor) / 1e18) * price) / 1e18;
            debt += (borrow * price) / 1e18;
        }
        return weighted - debt;
    }

    function _venusOracle() private view returns (address oracle_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(abi.encodeWithSignature("oracle()"));
        assertTrue(ok, "oracle() call");
        oracle_ = abi.decode(data, (address));
    }

    function _venusPrice(address vToken_) private view returns (uint256 price_) {
        (bool ok, bytes memory data) = _venusOracle().staticcall(
            abi.encodeWithSignature("getUnderlyingPrice(address)", vToken_)
        );
        assertTrue(ok, "getUnderlyingPrice() call");
        price_ = abi.decode(data, (uint256));
    }

    function _accountLiquidity() private view returns (uint256 liquidity_, uint256 shortfall_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(
            abi.encodeWithSignature("getAccountLiquidity(address)", address(vault))
        );
        assertTrue(ok, "getAccountLiquidity() call");
        uint256 error;
        (error, liquidity_, shortfall_) = abi.decode(data, (uint256, uint256, uint256));
        assertEq(error, 0, "getAccountLiquidity error");
    }
}
