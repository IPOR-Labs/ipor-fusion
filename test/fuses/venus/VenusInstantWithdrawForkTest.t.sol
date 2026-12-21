// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @notice Test-only contract that holds tokens and pays them to its caller (the vault, inside the delegatecall of
///         `VenusSecondInstantWithdrawFuse`)
contract VenusInstantWithdrawFunder {
    using SafeERC20 for IERC20;

    function pay(address token_, uint256 amount_) external returns (uint256 paid_) {
        uint256 balance = IERC20(token_).balanceOf(address(this));
        paid_ = amount_ > balance ? balance : amount_;
        IERC20(token_).safeTransfer(msg.sender, paid_);
    }
}

/// @notice Test-only second instant withdraw entry: pays what the first entry could not pay from a funded helper
contract VenusSecondInstantWithdrawFuse {
    address public immutable VERSION;
    uint256 public immutable MARKET_ID;
    VenusInstantWithdrawFunder public immutable FUNDER;

    event VenusSecondInstantWithdrawPaid(address token, uint256 amount);

    constructor(VenusInstantWithdrawFunder funder_) {
        VERSION = address(this);
        MARKET_ID = IporFusionMarkets.ERC20_VAULT_BALANCE;
        FUNDER = funder_;
    }

    /// @dev params[0] = amount (filled by the vault), params[1] = token
    function instantWithdraw(bytes32[] calldata params_) external {
        address token = address(uint160(uint256(params_[1])));
        uint256 paid = FUNDER.pay(token, uint256(params_[0]));
        emit VenusSecondInstantWithdrawPaid(token, paid);
    }
}

/// @title VenusInstantWithdrawForkTest
/// @notice IL-9833. Instant withdraw of `MoonwellSupplyFuse` on the Venus core pool with real user withdrawals
///         through `PlasmaVault.withdraw`. The second entry is the test-only `VenusSecondInstantWithdrawFuse`.
contract VenusInstantWithdrawForkTest is VenusForkTestBase {
    bytes32 private constant EXIT_TOPIC = keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)");
    bytes32 private constant FAILED_TOPIC = keccak256("MoonwellSupplyExitFailed(address,address,address,uint256)");
    bytes32 private constant SECOND_TOPIC = keccak256("VenusSecondInstantWithdrawPaid(address,uint256)");
    bytes32 private constant FUSE_FAILED_TOPIC = keccak256("InstantWithdrawalFuseFailed(address,uint256,bytes4)");
    /// @dev selector of the revert data of the mocked failing read, distinct from any Venus or vault error
    bytes4 private constant READ_FAILURE_SELECTOR = 0xdeadbeef;

    VenusInstantWithdrawFunder private _funder;
    VenusSecondInstantWithdrawFuse private _secondFuse;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 43;
    }

    /// @dev This suite pins the venue's own behaviour on the instant path (refusal at the Venus limit, the edge), so
    ///      the minimum health factor of the fuses (IL-9860) is set to 1e18, which adds nothing to the Venus limit. The
    ///      check itself is tested in `VenusHealthFactorForkTest`.
    function _minHealthFactor() internal pure override returns (uint256) {
        return 1e18;
    }

    function setUp() public override {
        super.setUp();
        _funder = new VenusInstantWithdrawFunder();
        _secondFuse = new VenusSecondInstantWithdrawFuse(_funder);
        deal(C.USDT, address(_funder), 100_000e18);
        address[] memory fuses = new address[](1);
        fuses[0] = address(_secondFuse);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).addFuses(fuses);
    }

    // ------------------------------------------------------------------ tests

    function testInstantWithdrawPaysFromVenus() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        (uint256 exits, uint256 exitAmount) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 1, "one Venus exit");
        assertGe(exitAmount, 30_000e18, "Venus paid at least the request");
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 0, "no failed exit");
        (uint256 seconds_, ) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 0, "second entry not needed");
        assertEq(IERC20(C.USDT).balanceOf(address(_funder)), 100_000e18, "funder untouched");
        assertApproxEqAbs(_supplied(C.V_USDT), USER_DEPOSIT - exitAmount, VALUE_TOLERANCE, "position reduced");
        _assertNavMatchesVenus("after instant withdraw");
    }

    function testInstantWithdrawTakesMarketCashAndNextEntryPaysTheRest() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        _drainCash(C.V_USDT, 5_000e18);
        uint256 cash = IVenusVToken(C.V_USDT).getCash();
        assertEq(cash, 5_000e18, "market cash");
        uint256 positionBefore = _supplied(C.V_USDT);

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        (uint256 exits, uint256 exitAmount) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 1, "one Venus exit");
        assertEq(exitAmount, cash, "Venus exit carries exactly the market cash");
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 0, "no failed exit");
        (uint256 seconds_, uint256 secondAmount) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 1, "second entry paid once");
        assertGt(secondAmount, 0, "second entry paid the rest");
        assertEq(IVenusVToken(C.V_USDT).getCash(), 0, "cash fully used");
        assertApproxEqAbs(_supplied(C.V_USDT), positionBefore - cash, VALUE_TOLERANCE, "position reduced by the cash");
        _assertNavMatchesVenus("after capped instant withdraw");
    }

    /// @dev without a second entry the failed exit leaves the vault without USDT, so the vault withdrawal reverts
    function testInstantWithdrawWithRedeemPausedRevertsUserWithdrawal() public {
        _configure(false);
        _supply(C.USDT, USER_DEPOSIT);
        _pauseAction(C.V_USDT, ACTION_REDEEM);
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));

        vm.prank(TestAddresses.USER);
        // measured on the fork: the paused redeem is swallowed by the fuse (one MoonwellSupplyExitFailed), the vault is
        // left without USDT and the USDT transfer to the user reverts with the BEP20 text
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "BEP20: transfer amount exceeds balance"));
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 0, "user received nothing");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "position unchanged");
        _assertNavMatchesVenus("after reverted withdrawal");
    }

    function testInstantWithdrawWithRedeemPausedIsReportedAndNextEntryPays() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        _pauseAction(C.V_USDT, ACTION_REDEEM);
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        (uint256 fails, uint256 failedAmount) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 1, "exactly one failed exit");
        assertGt(failedAmount, 0, "failed exit carries the attempted amount");
        (uint256 exits, ) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 0, "no successful exit");
        (uint256 seconds_, uint256 secondAmount) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 1, "second entry paid once");
        assertGe(secondAmount, 30_000e18, "second entry paid the whole request");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "position unchanged");
        _assertNavMatchesVenus("after reported exit");
    }

    function testInstantWithdrawOfCollateralSecuringDebtIsRefusedAndNextEntryPays() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        _enable(C.V_USDT);

        // borrow 90% of the borrowing power so that redeeming 30k breaks it for any collateral factor
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(abi.encodeWithSignature("markets(address)", C.V_USDT));
        assertTrue(ok, "markets() call");
        (, uint256 collateralFactor) = abi.decode(data, (bool, uint256));
        assertGt(collateralFactor, 0, "USDT is collateral");
        uint256 borrowUsdc = (((_supplied(C.V_USDT) * collateralFactor) / 1e18) * 90 * _price(C.USDT)) /
            (100 * _price(C.USDC));
        _borrow(C.USDC, borrowUsdc);
        _assertNavMatchesVenus("with debt");
        _assertVaultTotalsMatch("with debt");
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        uint256 debtBefore = _debt(C.V_USDC);

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 1, "exactly one failed exit");
        (uint256 exits, ) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 0, "no successful exit");
        (uint256 seconds_, ) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 1, "second entry paid once");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "collateral unchanged");
        assertEq(_debt(C.V_USDC), debtBefore, "debt unchanged");
        _assertNavMatchesVenus("after refused exit");
    }

    /// @dev pins existing behaviour: with a Venus treasury fee the exit pays only (1 - fee) of the amount, the
    ///      vault pulls once for `assets + 10` wei in `withdraw`, so without a second entry the user withdrawal reverts
    function testTreasuryFeeWithVenusEntryAloneRevertsUserWithdrawal() public {
        _configure(false);
        _supply(C.USDT, USER_DEPOSIT);
        _setTreasuryPercent(1e16); // 1%
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "no idle USDT");
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        uint256 userSharesBefore = vault.balanceOf(TestAddresses.USER);

        vm.prank(TestAddresses.USER);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "BEP20: transfer amount exceeds balance"));
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 0, "user received nothing");
        assertEq(vault.balanceOf(TestAddresses.USER), userSharesBefore, "user shares unchanged");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "position unchanged");
        _assertNavMatchesVenus("after reverted withdrawal with a fee");
    }

    /// @dev the next entry covers the fee gap; the fee lowers NAV (measured: pulled vs paid logged)
    function testTreasuryFeeIsCoveredByNextEntry() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        _setTreasuryPercent(1e16); // 1%
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "no idle USDT");
        assertEq(IERC20(C.USDT).balanceOf(_treasury()), 0, "treasury starts empty");
        uint256 navBefore = vault.totalAssets();

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        (uint256 exits, uint256 exitAmount) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 1, "exactly one Venus exit");
        assertEq(exitAmount, 30_000e18 + 10, "exit amount is the shortfall (assets + 10 wei, zero idle)");
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 0, "no failed exit");
        (uint256 seconds_, uint256 secondAmount) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 1, "second entry paid once");
        // Venus paid exitAmount * (1 - 1%); the second entry covers the rest of the request
        uint256 venusPaid = (exitAmount * 99) / 100;
        emit log_named_uint("fee: pulled from Venus", exitAmount);
        emit log_named_uint("fee: paid by Venus", venusPaid);
        emit log_named_uint("fee: paid by second entry", secondAmount);
        assertApproxEqAbs(secondAmount, 30_000e18 - venusPaid, 20, "second entry pays the 1% gap");
        assertApproxEqAbs(
            IERC20(C.USDT).balanceOf(address(_funder)),
            100_000e18 - secondAmount,
            0,
            "funder paid the second entry amount"
        );
        // The fee is lost by the vault: the treasury received it in USDT (measured from its balance). The helper pays
        // the gap from outside the vault valuation, so NAV after = NAV before - user payout - fee + second entry inflow
        uint256 fee = IERC20(C.USDT).balanceOf(_treasury());
        assertApproxEqAbs(fee, exitAmount - venusPaid, 20, "treasury received the 1% fee");
        assertGt(fee, 299e18, "fee is about 300 USDT");
        assertApproxEqAbs(
            vault.totalAssets(),
            navBefore - 30_000e18 - fee + secondAmount,
            TOTALS_TOLERANCE,
            "NAV = before - payout - fee + helper inflow"
        );
        _assertNavMatchesVenus("after withdrawal with a fee covered by the second entry");
    }

    /// @dev pins the venue's behaviour with the minimum health factor at 1e18: Venus checks only its own limit; a user withdrawal
    ///      sized from `getAccountLiquidity` is paid by Venus and leaves the vault account about at the liquidation edge.
    ///      With a real minimum (IL-9860) the vault skips this entry: `VenusHealthFactorForkTest`
    function testInstantWithdrawOfEnteredCollateralDownToTheBorrowLimit() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        _enable(C.V_USDT);

        uint256 collateralFactor = _collateralFactor(C.V_USDT);
        assertGt(collateralFactor, 0, "USDT is collateral");
        (uint256 liquidity0, ) = _accountLiquidity();
        // borrow about 50% of the borrowing power (USDC, priced by the Venus oracle)
        uint256 borrowUsdc = (liquidity0 * 50 * 1e18) / (100 * _venusPrice(C.V_USDC));
        _borrow(C.USDC, borrowUsdc);
        (uint256 liquidity, uint256 shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "healthy before the withdrawal");
        assertGt(liquidity, 0, "liquidity before the withdrawal");

        // withdrawal that consumes 99.9% of the remaining liquidity at the collateral factor
        uint256 amount = (((liquidity * 999) / 1000) * 1e36) / (collateralFactor * _venusPrice(C.V_USDT));
        assertGt(amount, 0, "amount");
        assertLt(amount, USER_DEPOSIT, "amount within the position");
        uint256 debtBefore = _debt(C.V_USDC);

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(amount, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), amount, "user received the amount");
        (uint256 exits, ) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 1, "paid by one Venus exit");
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 0, "no failed exit");
        (uint256 seconds_, ) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 0, "second entry not needed");
        assertEq(_debt(C.V_USDC), debtBefore, "debt unchanged");
        (uint256 liquidityAfter, uint256 shortfallAfter) = _accountLiquidity();
        emit log_named_uint("edge: liquidity before (USD 1e18)", liquidity);
        emit log_named_uint("edge: liquidity after (USD 1e18)", liquidityAfter);
        assertEq(shortfallAfter, 0, "no shortfall after");
        assertLt(liquidityAfter, liquidity / 500, "liquidity is below 0.2% of the previous value");
        _assertNavMatchesVenus("after withdrawal to the borrow limit");
    }

    /// @dev A read that fails before the `try` (`getCash`) is not caught by the fuse: the vault skips the entry
    ///      with `InstantWithdrawalFuseFailed` and the next entry pays
    function testReadFailureBeforeTryIsSkippedByVaultAndNextEntryPays() public {
        _configure(true);
        _supply(C.USDT, USER_DEPOSIT);
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        _mockFailingCash();

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.clearMockedCalls();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 30_000e18, "user received 30k");
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == FUSE_FAILED_TOPIC
            ) {
                (address fuse, uint256 index, bytes4 selector) = abi.decode(logs[i].data, (address, uint256, bytes4));
                assertEq(fuse, address(supplyFuse), "failed entry is the Venus supply fuse");
                assertEq(index, 0, "failed entry index");
                assertEq(selector, READ_FAILURE_SELECTOR, "selector of the read failure");
                ++found;
            }
        }
        assertEq(found, 1, "exactly one InstantWithdrawalFuseFailed");
        // no MoonwellSupplyExitFailed and no exit: the read stands before the try block (fail closed)
        (uint256 fails, ) = _countAndAmount(logs, FAILED_TOPIC);
        assertEq(fails, 0, "no MoonwellSupplyExitFailed");
        (uint256 exits, ) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(exits, 0, "no MoonwellSupplyExitFuse");
        (uint256 seconds_, uint256 secondAmount) = _countAndAmount(logs, SECOND_TOPIC);
        assertEq(seconds_, 1, "second entry paid once");
        assertGe(secondAmount, 30_000e18, "second entry paid the whole request");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "Venus position unchanged");
        _assertNavMatchesVenus("after skipped entry");
    }

    /// @dev The same failing read with the Venus entry alone leaves the vault without USDT and reverts the user
    function testReadFailureBeforeTryWithVenusEntryAloneRevertsUserWithdrawal() public {
        _configure(false);
        _supply(C.USDT, USER_DEPOSIT);
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        uint256 userSharesBefore = vault.balanceOf(TestAddresses.USER);
        _mockFailingCash();

        vm.prank(TestAddresses.USER);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "BEP20: transfer amount exceeds balance"));
        vault.withdraw(30_000e18, TestAddresses.USER, TestAddresses.USER);
        vm.clearMockedCalls();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 0, "user received nothing");
        assertEq(vault.balanceOf(TestAddresses.USER), userSharesBefore, "user shares unchanged");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "Venus position unchanged");
        _assertNavMatchesVenus("after reverted withdrawal");
    }

    // ------------------------------------------------------------------ helpers
    /// @dev Makes `getCash` of vUSDT revert with data (only the supply fuse reads it; `balanceOfUnderlying` is also read
    ///      by the balance fuse during the market refresh, so it is not mocked and only this read is covered)
    function _mockFailingCash() private {
        vm.mockCallRevert(
            C.V_USDT,
            abi.encodeWithSignature("getCash()"),
            abi.encodeWithSelector(READ_FAILURE_SELECTOR, uint256(1))
        );
    }

    function _treasury() private returns (address) {
        return makeAddr("venusTreasury");
    }

    /// @dev Entry 0 is the Venus supply fuse for USDT; entry 1 (optional) is the test-only second fuse
    function _configure(bool withSecond_) private {
        InstantWithdrawalFusesParamsStruct[] memory entries = new InstantWithdrawalFusesParamsStruct[](
            withSecond_ ? 2 : 1
        );
        entries[0] = _instantEntry(address(supplyFuse), C.USDT);
        if (withSecond_) {
            entries[1] = _instantEntry(address(_secondFuse), C.USDT);
        }
        _configInstantWithdraw(entries);
    }

    function _collateralFactor(address vToken_) private view returns (uint256 factor_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(abi.encodeWithSignature("markets(address)", vToken_));
        assertTrue(ok, "markets() call");
        (, factor_) = abi.decode(data, (bool, uint256));
    }

    /// @dev Venus account liquidity of the vault in USD (1e18), through staticcall
    function _accountLiquidity() private view returns (uint256 liquidity_, uint256 shortfall_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(
            abi.encodeWithSignature("getAccountLiquidity(address)", address(vault))
        );
        assertTrue(ok, "getAccountLiquidity() call");
        uint256 error;
        (error, liquidity_, shortfall_) = abi.decode(data, (uint256, uint256, uint256));
        assertEq(error, 0, "getAccountLiquidity error");
    }

    /// @dev Venus oracle price of the underlying of `vToken_` (USD, scaled so that price * amount / 1e18 is USD 1e18)
    function _venusPrice(address vToken_) private view returns (uint256 price_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(abi.encodeWithSignature("oracle()"));
        assertTrue(ok, "oracle() call");
        address oracle = abi.decode(data, (address));
        (ok, data) = oracle.staticcall(abi.encodeWithSignature("getUnderlyingPrice(address)", vToken_));
        assertTrue(ok, "getUnderlyingPrice() call");
        price_ = abi.decode(data, (uint256));
    }

    function _countAndAmount(
        Vm.Log[] memory logs_,
        bytes32 topic_
    ) private view returns (uint256 count_, uint256 amount_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                if (topic_ == SECOND_TOPIC) {
                    (, amount_) = abi.decode(logs_[i].data, (address, uint256));
                } else {
                    (, , , amount_) = abi.decode(logs_[i].data, (address, address, address, uint256));
                }
                ++count_;
            }
        }
    }
}
