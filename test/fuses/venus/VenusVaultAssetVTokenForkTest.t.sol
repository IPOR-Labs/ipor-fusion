// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {MoonwellBorrowFuse} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {MoonwellEnableMarketFuse} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";
import {VenusInstantWithdrawFunder, VenusSecondInstantWithdrawFuse} from "./VenusInstantWithdrawForkTest.t.sol";

/// @title VenusVaultAssetVTokenForkBase
/// @notice A vault whose own underlying asset is a vToken (vUSDT) that is also granted in market 64. The vault counts
///         its vUSDT as idle, so `MoonwellBalanceFuse` skips that supply (IL-9739). The same idle vTokens must then
///         never become collateral: a debt against them would be the only entry of market 64, its zero floor would
///         hide it and the NAV would be overstated by the debt (measured before the fix on this fork: a borrow of
///         60,000 USDC against 100,000 USD of idle vUSDT raised the NAV 1.60 times, market 64 valued at 0). The
///         enable-market fuse refuses to enable that vToken and the borrow fuse refuses to borrow from its market
///         (a borrow enters the borrowed market).
abstract contract VenusVaultAssetVTokenForkBase is VenusForkTestBase {
    function _vaultUnderlying() internal pure override returns (address) {
        return C.V_USDT;
    }

    /// @dev The user mints vUSDT on Venus and deposits the vTokens. The vault price of one vUSDT (8 decimals) is the
    ///      exchange rate times the vault price of USDT.
    function _initialDeposit() internal override {
        uint256 usdtPerVToken = (IVenusVToken(C.V_USDT).exchangeRateStored() * 1e8) / 1e18;
        _setVaultPrice(C.V_USDT, (usdtPerVToken * (_price(C.USDT) / 1e10)) / 1e18);
        deal(C.USDT, TestAddresses.USER, USER_DEPOSIT);
        vm.startPrank(TestAddresses.USER);
        IERC20(C.USDT).approve(C.V_USDT, USER_DEPOSIT);
        assertEq(IVenusVToken(C.V_USDT).mint(USER_DEPOSIT), 0, "mint vUSDT");
        uint256 vTokens = IERC20(C.V_USDT).balanceOf(TestAddresses.USER);
        IERC20(C.V_USDT).approve(address(vault), vTokens);
        vault.deposit(vTokens, TestAddresses.USER);
        vm.stopPrank();
    }
}

/// @title VenusVaultAssetVTokenForkTest
/// @notice Refusals and valuation rules of the vault whose underlying asset is a vToken
contract VenusVaultAssetVTokenForkTest is VenusVaultAssetVTokenForkBase {
    uint256 private _nav;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 56;
    }

    function setUp() public override {
        super.setUp();
        assertEq(vault.asset(), C.V_USDT, "vault asset is vUSDT");
        _refresh();
        _nav = vault.totalAssets();
    }

    /// @notice IL-9739 on a real vault: the idle vUSDT is the whole NAV and market 64 adds nothing
    function testIdleVaultAssetIsNotCountedTwice() public view {
        assertEq(_marketBalance(), 0, "market 64 does not count the idle vUSDT again");
        assertEq(_nav, IERC20(C.V_USDT).balanceOf(address(vault)), "NAV is the idle vUSDT");
    }

    function testEnableOfVaultAssetIsRefused() public {
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseVaultUnderlyingMToken.selector,
                C.V_USDT
            ),
            address(enableFuse),
            _enableData(C.V_USDT)
        );

        // also inside a batch, and the batch is all or nothing
        address[] memory batch = new address[](2);
        batch[0] = C.V_BTC;
        batch[1] = C.V_USDT;
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseVaultUnderlyingMToken.selector,
                C.V_USDT
            ),
            address(enableFuse),
            _enableData(batch)
        );
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT not entered");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC not entered");
    }

    /// @notice A borrow enters the borrowed market, so a borrow of USDT would make the idle vUSDT collateral
    function testBorrowFromVaultAssetMarketIsRefused() public {
        FuseAction memory action = _borrowAction(C.USDT, 1_000e18);
        _expectExecRevert(
            abi.encodeWithSelector(MoonwellBorrowFuse.MoonwellBorrowFuseVaultUnderlyingMToken.selector, C.V_USDT),
            action.fuse,
            action.data
        );
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT not entered");
    }

    /// @notice With the idle vUSDT never entered, Venus gives no borrowing power for it: the hidden debt of the PoC
    ///         cannot be opened; Venus reverts the borrow with its `math error` text
    function testDebtAgainstIdleVaultAssetCannotBeOpened() public {
        FuseAction memory action = _borrowAction(C.USDC, 1_000e18);
        _expectExecRevertText("math error", action.fuse, action.data);
        assertEq(_debt(C.V_USDC), 0, "no debt");
        assertEq(vault.totalAssets(), _nav, "NAV unchanged");
    }

    /// @notice Other collateral works as in every vault, and its debt is visible: the borrow does not move the NAV
    function testDebtAgainstOtherCollateralIsVisible() public {
        uint256 btcb = (50_000e18 * 1e18) / _price(C.BTCB);
        deal(C.BTCB, address(vault), btcb);
        _supply(C.BTCB, btcb);
        _enable(C.V_BTC);
        uint256 navBeforeBorrow = vault.totalAssets();
        assertGt(navBeforeBorrow, _nav, "the BTCB given to the vault raised the NAV");

        _borrow(C.USDC, (25_000e18 * 1e18) / _price(C.USDC));

        // the borrowed USDC is counted in market 7 and the debt in market 64; 1e-6 covers rounding and price decimals
        assertApproxEqRel(vault.totalAssets(), navBeforeBorrow, 1e12, "a borrow does not change the NAV");
        // the market value is kept in the vault asset (vUSDT, 8 decimals); in USD it is 50,000 - 25,000
        uint256 marketUsd = (_marketBalance() * _price(C.V_USDT)) / 1e8;
        assertApproxEqRel(marketUsd, 25_000e18, 1e16, "market 64 = BTCB supply minus the debt");
    }

    /// @notice A disable of the vault asset stays possible (for a vault that entered it before this rule)
    function testDisableOfVaultAssetIsAllowed() public {
        address[] memory vTokens = new address[](1);
        vTokens[0] = C.V_USDT;
        vm.prank(address(vault));
        COMPTROLLER.enterMarkets(vTokens);
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "entered directly");

        _disable(C.V_USDT);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "disabled through the fuse");
    }

    /// @notice A vault that entered its own vUSDT outside the fuses would count the idle vTokens as collateral behind
    ///         a new debt that the balance fuse does not value, so any borrow is refused with the full error data
    function testBorrowOfAnotherAssetIsRefusedWhileVaultAssetIsEntered() public {
        _enterVaultAssetAndPrepareBtcbCollateral();

        FuseAction memory action = _borrowAction(C.USDC, 1_000e18);
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellBorrowFuse.MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral.selector,
                C.V_USDT
            ),
            action.fuse,
            action.data
        );
        assertEq(_debt(C.V_USDC), 0, "no debt opened");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "still entered");
    }

    /// @notice The refusal is tied to the membership: once the vault asset is disabled the same borrow goes through
    function testBorrowPassesAgainAfterVaultAssetIsDisabled() public {
        _enterVaultAssetAndPrepareBtcbCollateral();
        _disable(C.V_USDT);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "disabled through the fuse");

        uint256 amount = (10_000e18 * 1e18) / _price(C.USDC);
        _borrow(C.USDC, amount);

        assertApproxEqAbs(_debt(C.V_USDC), amount, 1e12, "the borrow opened the debt");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT stays out");
    }

    /// @notice An instant withdraw that reaches the entry of the vault asset returns without redeeming: the idle vUSDT
    ///         is not turned into USDT. The next entry pays the rest and the user gets exactly the request.
    function testInstantWithdrawOfVaultAssetIsNotRedeemed() public {
        uint256 btcb = (50_000e18 * 1e18) / _price(C.BTCB);
        deal(C.BTCB, address(vault), btcb);
        _supply(C.BTCB, btcb);
        _refresh();

        VenusInstantWithdrawFunder funder = new VenusInstantWithdrawFunder();
        VenusSecondInstantWithdrawFuse second = new VenusSecondInstantWithdrawFuse(funder);
        address[] memory fuses = new address[](1);
        fuses[0] = address(second);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).addFuses(fuses);
        InstantWithdrawalFusesParamsStruct[] memory entries = new InstantWithdrawalFusesParamsStruct[](2);
        entries[0] = _instantEntry(address(supplyFuse), C.USDT);
        entries[1] = _instantEntry(address(second), C.V_USDT);
        _configInstantWithdraw(entries);
        deal(C.V_USDT, address(funder), 1e15);

        uint256 idle = IERC20(C.V_USDT).balanceOf(address(vault));
        uint256 extra = idle / 100;
        uint256 request = idle + extra;
        assertGt(vault.totalAssets(), request, "the BTCB supply covers the request");
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(request, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 exits;
        uint256 paidBySecond;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)")) {
                ++exits;
            }
            if (logs[i].topics[0] == keccak256("VenusSecondInstantWithdrawPaid(address,uint256)")) {
                (, paidBySecond) = abi.decode(logs[i].data, (address, uint256));
            }
        }
        assertEq(exits, 0, "the vault asset entry redeemed nothing");
        assertGe(paidBySecond, extra, "the second entry paid the shortfall");
        assertEq(IERC20(C.V_USDT).balanceOf(TestAddresses.USER), request, "user received the request in vUSDT");
        assertEq(IERC20(C.V_USDT).balanceOf(address(vault)), idle + paidBySecond - request, "idle vUSDT not redeemed");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), usdtBefore, "no USDT came out of the idle vUSDT");
    }

    /// @notice The ALPHA exit of the vault asset (an unwrap of idle vUSDT into USDT) stays allowed
    function testAlphaExitOfVaultAssetIsAllowed() public {
        uint256 vTokensBefore = IERC20(C.V_USDT).balanceOf(address(vault));
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));

        _withdraw(C.USDT, 10_000e18);

        assertEq(IERC20(C.USDT).balanceOf(address(vault)) - usdtBefore, 10_000e18, "USDT unwrapped");
        assertLt(IERC20(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "idle vUSDT reduced");
        assertEq(_marketBalance(), 0, "market 64 still does not count the idle vUSDT");
    }

    /// @dev The vault enters its own vUSDT directly (not through the fuse) and holds BTCB supply in market 64
    function _enterVaultAssetAndPrepareBtcbCollateral() private {
        vm.prank(address(vault));
        COMPTROLLER.enterMarkets(_one(C.V_USDT));
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "entered directly");

        uint256 btcb = (50_000e18 * 1e18) / _price(C.BTCB);
        deal(C.BTCB, address(vault), btcb);
        _supply(C.BTCB, btcb);
        _enable(C.V_BTC);
    }
}

/// @title VenusVaultAssetDebtAccrualForkTest
/// @notice Interest on a debt in the market of the vault's own underlying vToken. The balance fuse does not count the
///         idle vUSDT supply, so nothing else accrues that market: the debt must be read with `borrowBalanceCurrent`.
/// @dev Advances blocks, so it holds exactly one test.
contract VenusVaultAssetDebtAccrualForkTest is VenusVaultAssetVTokenForkBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 57;
    }

    function testDebtOfVaultAssetMarketAccruesBeforeValuation() public {
        uint256 btcb = (50_000e18 * 1e18) / _price(C.BTCB);
        deal(C.BTCB, address(vault), btcb);
        _supply(C.BTCB, btcb);

        // the debt is opened directly as the vault; the borrow also enters the vUSDT market
        vm.prank(address(vault));
        assertEq(IVenusVToken(C.V_USDT).borrow(20_000e18), 0, "direct borrow of USDT");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "borrow entered vUSDT");
        _refresh();
        uint256 storedDebt = IVenusVToken(C.V_USDT).borrowBalanceStored(address(vault));

        // the value after the blocks, read through the accruing views, in a snapshot that is then discarded
        uint256 snapshot = vm.snapshotState();
        _roll(1_000_000);
        uint256 currentDebt = _debt(C.V_USDT);
        uint256 expectedUsd = (_supplied(C.V_BTC) * _price(C.BTCB)) / 1e18 - (currentDebt * _price(C.USDT)) / 1e18;
        vm.revertToState(snapshot);
        assertGt(currentDebt, storedDebt + 1e18, "interest of at least 1 USD accrues over the blocks");

        _roll(1_000_000);
        assertEq(IVenusVToken(C.V_USDT).borrowBalanceStored(address(vault)), storedDebt, "nothing accrued the market");
        _refresh();

        uint256 marketUsd = (_marketBalance() * _price(C.V_USDT)) / 1e8;
        assertApproxEqAbs(marketUsd, expectedUsd, 1e15, "the debt is valued with its accrued interest");
    }
}
