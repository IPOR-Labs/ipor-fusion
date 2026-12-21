// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuse,
    MoonwellEnableMarketFuseEnterData,
    MoonwellEnableMarketFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @notice Comptroller stand-in: has code and a non-zero `oracle()`, so a fuse constructor accepts it
contract VenusOtherComptrollerStub {
    function oracle() external pure returns (address) {
        return address(0xFEED);
    }
}

/// @title VenusBorrowForkTest
/// @notice IL-9833. Borrow and repay through the Moonwell borrow fuse on the Venus core pool (market 64):
///         BTCB and WBNB collateral, USDT debt, partial and full repay, refusals of tokens and vTokens outside the
///         substrates, and the transient entry points. After each step the market 64 value is compared with an
///         independent value computed from Venus views.
contract VenusBorrowForkTest is VenusForkTestBase {
    uint256 internal constant BORROW = 20_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 44;
    }

    function testBtcbCollateralBorrowUsdtPartialAndFullRepay() public {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);

        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _assertNavMatchesVenus("supply BTCB");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "supply alone does not enable the market");

        _enable(C.V_BTC);
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC enabled as collateral");
        _assertNavMatchesVenus("enable vBTC");
        uint256 totalBefore = vault.totalAssets();
        uint256 idleBefore = IERC20(C.USDT).balanceOf(address(vault));

        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT not entered before the borrow");
        _borrow(C.USDT, BORROW);
        assertEq(_debt(C.V_USDT), BORROW, "debt equals the borrowed amount");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore + BORROW, "borrowed USDT reached the vault");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "the borrow enters the vUSDT market");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "borrow keeps totalAssets");
        _assertNavMatchesVenus("borrow");

        _repay(C.USDT, 5_000e18);
        assertEq(_debt(C.V_USDT), BORROW - 5_000e18, "debt after the partial repay");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "partial repay keeps totalAssets");
        _assertNavMatchesVenus("partial repay");

        _repay(C.USDT, type(uint256).max);
        assertEq(_debt(C.V_USDT), 0, "debt cleared by the full repay");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance of vUSDT is zero");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore, "repaid exactly the debt");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "full repay keeps totalAssets");
        _assertNavMatchesVenus("full repay");

        _disable(C.V_BTC);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC disabled");
        _assertNavMatchesVenus("disable vBTC");

        _withdraw(C.BTCB, type(uint256).max);
        // the full exit is rounded down against the exchange rate and can leave at most one vToken unit of dust
        // (floor(floor(t * r / 1e18) * 1e18 / r) >= t - 1 for r > 1e18; measured: about 1.6e8 wei of BTCB)
        assertApproxEqAbs(
            IERC20(C.BTCB).balanceOf(address(vault)),
            OPEN_COLLATERAL_BTCB,
            1e10,
            "BTCB back in the vault"
        );
        _assertNavMatchesVenus("withdraw BTCB");
        _assertVaultTotalsMatch("withdraw BTCB");
    }

    function testWbnbCollateralBorrowUsdtAndFullRepay() public {
        // collateral worth twice the borrow, sized from the vault prices
        uint256 collateral = (2 * BORROW * _price(C.USDT)) / _price(C.WBNB);
        deal(C.WBNB, address(vault), collateral);

        _supply(C.WBNB, collateral);
        _assertNavMatchesVenus("supply WBNB");
        _enable(C.V_WBNB);
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_WBNB), "vWBNB enabled as collateral");
        _assertNavMatchesVenus("enable vWBNB");
        uint256 totalBefore = vault.totalAssets();

        _borrow(C.USDT, BORROW);
        assertEq(_debt(C.V_USDT), BORROW, "debt equals the borrowed amount");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "borrow keeps totalAssets");
        _assertNavMatchesVenus("borrow");

        _repay(C.USDT, type(uint256).max);
        assertEq(_debt(C.V_USDT), 0, "debt cleared by the full repay");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance of vUSDT is zero");
        _assertNavMatchesVenus("full repay");

        _disable(C.V_WBNB);
        _withdraw(C.WBNB, type(uint256).max);
        assertGt(IERC20(C.WBNB).balanceOf(address(vault)), 0, "WBNB back in the vault");
        _assertNavMatchesVenus("withdraw WBNB");
        _assertVaultTotalsMatch("withdraw WBNB");
    }

    function testRepayMaxWithoutFundsReverts() public {
        _openBtcbUsdtPosition();
        uint256 debt = _debt(C.V_USDT);
        assertEq(debt, OPEN_BORROW_USDT, "debt of the position");
        // the vault keeps less USDT than it owes
        deal(C.USDT, address(vault), debt / 10);

        _expectExecRevertText(
            "BEP20: transfer amount exceeds balance",
            address(borrowFuse),
            abi.encodeCall(MoonwellBorrowFuse.exit, (MoonwellBorrowFuseExitData(C.USDT, type(uint256).max)))
        );
        assertEq(_debt(C.V_USDT), debt, "debt unchanged by the refused repay");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "no allowance left behind");
    }

    function testBorrowAndRepayRejectTokenOutsideSubstrates() public {
        bytes memory unsupported = abi.encodeWithSelector(
            MoonwellBorrowFuse.MoonwellBorrowFuseUnsupportedAsset.selector,
            C.ETH
        );
        _expectExecRevert(
            unsupported,
            address(borrowFuse),
            abi.encodeCall(MoonwellBorrowFuse.enter, (MoonwellBorrowFuseEnterData(C.ETH, 1e18)))
        );
        _expectExecRevert(
            unsupported,
            address(borrowFuse),
            abi.encodeCall(MoonwellBorrowFuse.exit, (MoonwellBorrowFuseExitData(C.ETH, 1e18)))
        );
    }

    function testEnableAndDisableRejectVTokenOutsideSubstratesAndEmptyArray() public {
        bytes memory unsupported = abi.encodeWithSelector(
            MoonwellEnableMarketFuse.MoonwellEnableMarketFuseUnsupportedMToken.selector,
            C.V_ETH
        );
        _expectExecRevert(unsupported, address(enableFuse), _enableData(C.V_ETH));
        _expectExecRevert(unsupported, address(enableFuse), _disableData(C.V_ETH));

        bytes memory empty = abi.encodeWithSelector(
            MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEmptyArray.selector
        );
        _expectExecRevert(
            empty,
            address(enableFuse),
            abi.encodeCall(MoonwellEnableMarketFuse.enter, (MoonwellEnableMarketFuseEnterData(new address[](0))))
        );
        _expectExecRevert(
            empty,
            address(enableFuse),
            abi.encodeCall(MoonwellEnableMarketFuse.exit, (MoonwellEnableMarketFuseExitData(new address[](0))))
        );
    }

    function testBorrowFromVTokenOfAnotherComptrollerIsRefused() public {
        MoonwellBorrowFuse otherFuse = _otherComptrollerBorrowFuse();
        bytes memory refusal = abi.encodeWithSelector(
            MoonwellBorrowFuse.MoonwellBorrowFuseMTokenOfAnotherComptroller.selector,
            C.V_USDC,
            C.COMPTROLLER,
            otherFuse.COMPTROLLER()
        );
        assertTrue(otherFuse.COMPTROLLER() != C.COMPTROLLER, "the fuse is built on another comptroller");

        vm.expectCall(C.V_USDC, abi.encodeWithSelector(IVenusVToken.borrow.selector), 0);
        _expectExecRevert(
            refusal,
            address(otherFuse),
            abi.encodeCall(MoonwellBorrowFuse.enter, (MoonwellBorrowFuseEnterData(C.USDC, 1e18)))
        );
        assertEq(_debt(C.V_USDC), 0, "no debt created");
    }

    function testBorrowFromVTokenOfAnotherComptrollerIsRefusedTransient() public {
        MoonwellBorrowFuse otherFuse = _otherComptrollerBorrowFuse();
        bytes memory refusal = abi.encodeWithSelector(
            MoonwellBorrowFuse.MoonwellBorrowFuseMTokenOfAnotherComptroller.selector,
            C.V_USDC,
            C.COMPTROLLER,
            otherFuse.COMPTROLLER()
        );

        vm.expectCall(C.V_USDC, abi.encodeWithSelector(IVenusVToken.borrow.selector), 0);
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _setInputsAction(address(otherFuse), _assetAmountInputs(C.USDC, 1e18));
        actions[1] = FuseAction(address(otherFuse), abi.encodeWithSignature("enterTransient()"));
        _execExpectRevertData(actions, refusal);
        assertEq(_debt(C.V_USDC), 0, "no debt created");
    }

    /// @dev A borrow fuse built on a comptroller other than the one of vUSDC, registered in the vault
    function _otherComptrollerBorrowFuse() private returns (MoonwellBorrowFuse otherFuse_) {
        otherFuse_ = new MoonwellBorrowFuse(MARKET, address(new VenusOtherComptrollerStub()), _minHealthFactor());
        address[] memory fuses = new address[](1);
        fuses[0] = address(otherFuse_);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).addFuses(fuses);
    }

    function testBorrowEnterAndExitTransient() public {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _enable(C.V_BTC);
        uint256 idleBefore = IERC20(C.USDT).balanceOf(address(vault));

        // borrow: one `execute` with [setInputs, enterTransient, probe]
        bytes32[] memory outputs = _executeWithOutputs(_borrowTransientActions(C.USDT, 5_000e18), address(borrowFuse));
        assertEq(outputs.length, 3, "borrow outputs length");
        assertEq(outputs[0], _b(C.USDT), "borrow output asset");
        assertEq(outputs[1], _b(C.V_USDT), "borrow output market");
        assertEq(outputs[2], bytes32(uint256(5_000e18)), "borrow output amount");
        assertEq(_debt(C.V_USDT), 5_000e18, "debt after the transient borrow");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore + 5_000e18, "USDT received");
        _assertNavMatchesVenus("transient borrow");

        // partial repay: the output is the requested amount
        outputs = _executeWithOutputs(_repayTransientActions(C.USDT, 2_000e18), address(borrowFuse));
        assertEq(outputs.length, 3, "repay outputs length");
        assertEq(outputs[0], _b(C.USDT), "repay output asset");
        assertEq(outputs[1], _b(C.V_USDT), "repay output market");
        assertEq(outputs[2], bytes32(uint256(2_000e18)), "repay output amount");
        assertEq(_debt(C.V_USDT), 3_000e18, "debt after the transient partial repay");
        _assertNavMatchesVenus("transient partial repay");

        // full repay: the output is the REQUESTED amount (the maximum), not what Venus took (MoonwellBorrowFuse.sol:118)
        outputs = _executeWithOutputs(_repayTransientActions(C.USDT, type(uint256).max), address(borrowFuse));
        assertEq(outputs[2], bytes32(type(uint256).max), "repay output is the requested amount");
        assertEq(_debt(C.V_USDT), 0, "debt after the transient full repay");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idleBefore, "repaid exactly the debt");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance of vUSDT is zero");
        _assertNavMatchesVenus("transient full repay");
    }
}

/// @title VenusBorrowAccrualForkTest
/// @notice IL-9833. Single test contract because it moves blocks: Venus accrues per block number.
contract VenusBorrowAccrualForkTest is VenusForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 45;
    }

    function testDebtAccruesOverBlocksAndFullRepayClearsIt() public {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _enable(C.V_BTC);
        _borrow(C.USDT, 20_000e18);
        _assertNavMatchesVenus("borrow");
        assertEq(_debt(C.V_USDT), 20_000e18, "no accrual in the block of the borrow");

        _roll(100_000);
        // nothing has accrued vUSDT yet: the stored debt is still the borrowed amount (a view, it accrues nothing), and
        // the cached market value was written before the blocks passed
        assertEq(IVenusVToken(C.V_USDT).borrowBalanceStored(address(vault)), 20_000e18, "debt not accrued yet");

        // the vault refresh is the FIRST caller after the blocks passed, so the balance fuse must accrue the debt
        // itself; a fuse that read the stale stored debt would value the position too high
        _refresh();
        uint256 fusion = _marketBalance();

        // test side reads only after the refresh: they accrue vUSDT, in the same block as the fuse did
        uint256 debt = _debt(C.V_USDT);
        assertGt(debt, 20_000e18, "debt accrues over blocks");
        emit log_named_decimal_uint("debt after 100000 blocks", debt, 18);
        uint256 accrued = debt - 20_000e18;
        // a stale debt read would put the cached value about `accrued` too high, so the comparison below would fail
        assertGt(accrued, 2 * VALUE_TOLERANCE, "accrued debt is above the tolerance");

        uint256 venus = _venusValueInUsdt();
        assertApproxEqAbs(fusion, venus, VALUE_TOLERANCE, "refresh priced the accrued debt");
        _assertNavMatchesVenus("after accrual");

        // the vault holds the borrowed USDT and the user deposit, so it covers the accrued debt
        _repay(C.USDT, type(uint256).max);
        assertEq(_debt(C.V_USDT), 0, "full repay clears the accrued debt");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance of vUSDT is zero");
        _assertNavMatchesVenus("full repay");
    }
}
