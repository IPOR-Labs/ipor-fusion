// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {HyperlendRepayWithATokensFuse} from "../../../contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @title HyperlendRepayWithATokensFuseForkTest
/// @notice IL-9776 T14. Repay with aTokens on a HyperEVM fork through `PlasmaVault.execute`: USDC and WHYPE debt,
///         with and without the collateral flag, `max`, the `minAmount` guard, and the rule that repay is never
///         blocked by the LTV cap or by MaxLtv substrates (present, below the current LTV, or malformed).
contract HyperlendRepayWithATokensFuseForkTest is HyperlendForkTestBase {
    bytes32 internal constant FUSE_EVENT =
        keccak256("HyperlendRepayWithATokensFuseEnter(address,address,uint256,uint256,uint256)");

    uint256 internal constant WHYPE_COLLATERAL = 100e18;
    uint256 internal constant USDC_DEBT = 100e6;
    uint256 internal constant USDC_DEPOSIT = 50e6;

    function _forkBlock() internal pure override returns (uint256) {
        return 5;
    }

    // ------------------------------------------------------------------ K3: USDC deposit repays USDC debt

    function test_RepayUsdcDebtFromUsdcDeposit_FlagOn() public {
        _openPositionAWithUsdcDeposit();
        assertTrue(_collateralFlag(C.USDC), "USDC flag on after supply");

        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 repay = 20e6;

        _execute(_repayWithATokensAction(C.USDC, repay, repay));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - repay, ROUNDING_TOLERANCE, "debt fell by repaid amount");
        assertApproxEqAbs(_supplied(C.USDC), suppliedBefore - repay, ROUNDING_TOLERANCE, "aToken fell by repaid");
        assertTrue(_collateralFlag(C.USDC), "flag still on");
    }

    function test_RepayUsdcDebtFromUsdcDeposit_FlagOff() public {
        _openPositionAWithUsdcDeposit();
        _execute(_disableCollateralAction(C.USDC));
        assertFalse(_collateralFlag(C.USDC), "USDC flag off");

        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 repay = 20e6;

        _execute(_repayWithATokensAction(C.USDC, repay, repay));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - repay, ROUNDING_TOLERANCE, "debt fell by repaid amount");
        assertApproxEqAbs(_supplied(C.USDC), suppliedBefore - repay, ROUNDING_TOLERANCE, "aToken fell by repaid");
        assertFalse(_collateralFlag(C.USDC), "flag stays off");
    }

    function test_RepayEmitsFuseAndPoolEvents() public {
        _openPositionAWithUsdcDeposit();
        uint256 repay = 10e6;

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _repayWithATokensAction(C.USDC, repay, repay);
        Vm.Log[] memory logs = _executeRecordLogs(actions);

        assertTrue(_hasLog(logs, address(vault), FUSE_EVENT), "fuse event emitted by the vault");
        assertTrue(_hasLog(logs, C.POOL, keccak256("Repay(address,address,address,uint256,bool)")), "pool Repay event");
    }

    // ------------------------------------------------------------------ K3: WHYPE deposit repays WHYPE debt

    function test_RepayWhypeDebtFromWhypeDeposit() public {
        // WHYPE debt against USDC collateral, plus a separate WHYPE deposit
        _openUsdcCollateralWhypeDebt(1000e6, 2e18);
        _dealToVault(C.WHYPE, 3e18);
        _execute(_supplyAction(C.WHYPE, 3e18));

        uint256 debtBefore = _debt(C.WHYPE);
        uint256 suppliedBefore = _supplied(C.WHYPE);
        uint256 repay = 1e18;
        assertGt(debtBefore, repay, "debt exceeds repay");
        assertGe(suppliedBefore, repay, "deposit covers repay");

        _execute(_repayWithATokensAction(C.WHYPE, repay, repay));

        assertApproxEqAbs(_debt(C.WHYPE), debtBefore - repay, ROUNDING_TOLERANCE, "WHYPE debt fell");
        assertApproxEqAbs(_supplied(C.WHYPE), suppliedBefore - repay, ROUNDING_TOLERANCE, "WHYPE aToken fell");
    }

    // ------------------------------------------------------------------ max

    function test_Max_RepaysAllDebtWhenATokenCovers() public {
        _openPositionAWithUsdcDeposit();
        // top up the deposit so it exceeds the debt
        _dealToVault(C.USDC, 100e6);
        _execute(_supplyAction(C.USDC, 100e6));

        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        assertGt(suppliedBefore, debtBefore, "aToken covers debt");

        _execute(_repayWithATokensAction(C.USDC, type(uint256).max, 0));

        assertEq(_debt(C.USDC), 0, "debt fully repaid");
        assertApproxEqAbs(_supplied(C.USDC), suppliedBefore - debtBefore, ROUNDING_TOLERANCE, "aToken fell by debt");
    }

    function test_Max_RepaysOnlyATokenBalanceWhenDebtIsLarger() public {
        _openPositionAWithUsdcDeposit();
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        assertGt(debtBefore, suppliedBefore, "debt exceeds aToken");

        _execute(_repayWithATokensAction(C.USDC, type(uint256).max, 0));

        assertApproxEqAbs(
            _debt(C.USDC),
            debtBefore - suppliedBefore,
            ROUNDING_TOLERANCE,
            "debt fell by aToken balance"
        );
        assertLe(_supplied(C.USDC), ROUNDING_TOLERANCE, "aToken drained");
    }

    /// @dev C-004, pinned as observed on the fork (HyperEVM, Hyperlend pool): with a USDC debt and no USDC aToken the
    ///      fuse forwards `max` (its own zero-balance no-op applies only to a finite amount), and the aToken burn
    ///      reverts with `InvalidBurnAmount()` (0x2075cc10; only the selector is pinned, not which pool step raises it). The whole `execute` reverts with that bare selector.
    function test_Max_WithZeroATokenBalance_RevertsInvalidBurnAmount() public {
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        assertEq(_supplied(C.USDC), 0, "no USDC aToken");
        uint256 debtBefore = _debt(C.USDC);
        assertGt(debtBefore, 0, "USDC debt exists");

        vm.prank(ALPHA);
        vm.expectRevert(abi.encodeWithSignature("InvalidBurnAmount()"));
        vault.execute(_single(_repayWithATokensAction(C.USDC, type(uint256).max, 0)));

        assertEq(_debt(C.USDC), debtBefore, "debt unchanged after revert");
        assertEq(_supplied(C.USDC), 0, "aToken still zero");
    }

    /// @dev C-004, pinned as observed on the fork: with a USDC aToken balance and no USDC debt, `max` is forwarded and
    ///      the pool reverts with `NoDebtOfSelectedType()` (0xf0788fb2); the call neither succeeds as a no-op nor
    ///      touches the aToken balance. A `max` repay in a batch therefore reverts the whole batch in both states.
    function test_Max_WithZeroDebt_RevertsNoDebtOfSelectedType() public {
        _openUsdcCollateral(100e6);
        uint256 suppliedBefore = _supplied(C.USDC);
        assertGt(suppliedBefore, 0, "USDC aToken exists");
        assertEq(_debt(C.USDC), 0, "no USDC debt");

        vm.prank(ALPHA);
        vm.expectRevert(abi.encodeWithSignature("NoDebtOfSelectedType()"));
        vault.execute(_single(_repayWithATokensAction(C.USDC, type(uint256).max, 0)));

        assertEq(_debt(C.USDC), 0, "still no debt");
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken unchanged after revert");
    }

    /// @dev Pinned as observed on the fork: a FINITE repay with aTokens and no debt is not a no-op either. The fuse
    ///      sees a positive aToken balance, forwards the clipped amount and the pool reverts with
    ///      `NoDebtOfSelectedType()` (0xf0788fb2); the whole `execute` reverts and the aToken balance is untouched.
    function test_Finite_WithZeroDebt_RevertsNoDebtOfSelectedType() public {
        _openUsdcCollateral(100e6);
        uint256 suppliedBefore = _supplied(C.USDC);
        assertGt(suppliedBefore, 10e6, "USDC aToken covers the finite amount");
        assertEq(_debt(C.USDC), 0, "no USDC debt");

        vm.prank(ALPHA);
        vm.expectRevert(abi.encodeWithSignature("NoDebtOfSelectedType()"));
        vault.execute(_single(_repayWithATokensAction(C.USDC, 10e6, 0)));

        assertEq(_debt(C.USDC), 0, "still no debt");
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken unchanged after revert");
    }

    function test_AmountAboveATokenIsCappedToBalance() public {
        _openPositionAWithUsdcDeposit();
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);

        // request more than the aToken balance but less than the debt
        _execute(_repayWithATokensAction(C.USDC, suppliedBefore + 10e6, 0));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - suppliedBefore, ROUNDING_TOLERANCE, "capped to balance");
    }

    function test_ZeroAmountAndZeroMinAmountIsNoop() public {
        _openPositionAWithUsdcDeposit();
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _repayWithATokensAction(C.USDC, 0, 0);
        Vm.Log[] memory logs = _executeRecordLogs(actions);

        assertFalse(_hasLog(logs, address(vault), FUSE_EVENT), "no event");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken unchanged");
    }

    function test_ZeroAmountWithPositiveMinAmountReverts() public {
        _openPositionAWithUsdcDeposit();
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);

        vm.prank(ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum.selector,
                C.USDC,
                1,
                0
            )
        );
        vault.execute(_single(_repayWithATokensAction(C.USDC, 0, 1)));

        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken unchanged");
    }

    // ------------------------------------------------------------------ minAmount guard

    function test_MinAmount_RevertsWhenRepaidBelowMinimum() public {
        _openPositionAWithUsdcDeposit();
        uint256 supplied = _supplied(C.USDC);
        uint256 debtBefore = _debt(C.USDC);

        // the request is capped to the aToken balance, so the repaid amount is `supplied`
        vm.prank(ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum.selector,
                C.USDC,
                supplied + 1,
                supplied
            )
        );
        vault.execute(_single(_repayWithATokensAction(C.USDC, supplied + 10e6, supplied + 1)));

        assertEq(_debt(C.USDC), debtBefore, "nothing changed after revert");
    }

    function test_MinAmount_PassesAtBoundary() public {
        _openPositionAWithUsdcDeposit();
        uint256 supplied = _supplied(C.USDC);
        uint256 debtBefore = _debt(C.USDC);

        _execute(_repayWithATokensAction(C.USDC, supplied + 10e6, supplied));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - supplied, ROUNDING_TOLERANCE, "repaid exactly the balance");
    }

    /// @dev C-011: the debt (about 100 USDC) limits the repayment below the request (140) and the aToken balance (150).
    ///      The fuse sends 140 to the pool, the pool repays only the debt, so the minimum (120) is compared with the
    ///      repaid amount (the debt), not with the sent amount. A mutation reporting the sent amount would not revert.
    function test_MinAmount_RevertsWhenDebtLimitsRepaidBelowMinimum() public {
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        _dealToVault(C.USDC, 150e6);
        _execute(_supplyAction(C.USDC, 150e6));
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        assertLt(debtBefore, 120e6, "debt below the minimum");
        assertGt(suppliedBefore, 140e6, "aToken covers the request");

        vm.prank(ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum.selector,
                C.USDC,
                120e6,
                debtBefore
            )
        );
        vault.execute(_single(_repayWithATokensAction(C.USDC, 140e6, 120e6)));

        assertEq(_debt(C.USDC), debtBefore, "debt unchanged after revert");
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken unchanged after revert");
    }

    /// @dev C-011 control: the same request with a minimum not above the debt passes; the debt goes to zero and the
    ///      aToken balance falls by the debt, not by the 140 sent to the pool.
    function test_MinAmount_PassesWhenDebtLimitedRepaidMeetsMinimum() public {
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        _dealToVault(C.USDC, 150e6);
        _execute(_supplyAction(C.USDC, 150e6));
        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);

        _execute(_repayWithATokensAction(C.USDC, 140e6, debtBefore));

        assertEq(_debt(C.USDC), 0, "debt fully repaid");
        assertApproxEqAbs(_supplied(C.USDC), suppliedBefore - debtBefore, ROUNDING_TOLERANCE, "aToken fell by debt");
    }

    function test_MinAmount_RevertsWhenNoATokenAndMinimumPositive() public {
        // position A without any USDC deposit: aToken balance is zero
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        assertEq(_supplied(C.USDC), 0, "no USDC aToken");

        _executePartialRevert(
            _repayWithATokensAction(C.USDC, 1e6, 1),
            HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum.selector
        );
    }

    function test_NoATokenAndZeroMinimum_IsNoop() public {
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        uint256 debtBefore = _debt(C.USDC);

        _execute(_repayWithATokensAction(C.USDC, 1e6, 0));

        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
    }

    // ------------------------------------------------------------------ K6: never blocked by the cap

    function test_AboveCap_AfterPriceMoveAndMaxLtvBelowCurrentLtv() public {
        _openPositionAWithUsdcDeposit();

        // WHYPE loses 20% on both views, so the LTV rises
        uint256 hypePrice = _price8(C.WHYPE);
        _mockBothPrices(C.WHYPE, (hypePrice * 80) / 100);
        // MaxLtv substrate far below any current LTV
        _grantSubstratesWithMaxLtv(0.01e18);

        uint256 debtBefore = _debt(C.USDC);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 repay = 20e6;

        _execute(_repayWithATokensAction(C.USDC, repay, repay));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - repay, ROUNDING_TOLERANCE, "repaid above the cap");
        assertApproxEqAbs(_supplied(C.USDC), suppliedBefore - repay, ROUNDING_TOLERANCE, "aToken fell");
    }

    function test_MaxLtvZeroSubstrate_DoesNotBlockRepay() public {
        _openPositionAWithUsdcDeposit();
        _grantSubstratesWithMaxLtv(0);

        uint256 debtBefore = _debt(C.USDC);
        _execute(_repayWithATokensAction(C.USDC, 10e6, 10e6));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - 10e6, ROUNDING_TOLERANCE, "repaid with MaxLtv = 0");
    }

    function test_MalformedMaxLtvWord_DoesNotBlockRepay() public {
        _openPositionAWithUsdcDeposit();
        // tag 0x01 with a non-zero reserved bit: not canonical, would revert the borrow-side cap check
        bytes32 malformed = bytes32((uint256(1) << 248) | (uint256(1) << 100) | 0.5e18);
        assertTrue(HyperlendSubstrateLib.isMaxLtvSubstrate(malformed), "tagged as MaxLtv");
        assertFalse(HyperlendSubstrateLib.isCanonicalMaxLtvSubstrate(malformed), "not canonical");
        _grantSubstratesWithRawWord(malformed);

        uint256 debtBefore = _debt(C.USDC);
        _execute(_repayWithATokensAction(C.USDC, 10e6, 10e6));

        assertApproxEqAbs(_debt(C.USDC), debtBefore - 10e6, ROUNDING_TOLERANCE, "repaid with malformed word");
    }

    // ------------------------------------------------------------------ K7: grant required, MaxLtv irrelevant

    function test_UnsupportedAsset_RevertsWithoutGrant() public {
        _openPositionAWithUsdcDeposit();

        // replace the grant with WHYPE only: USDC is no longer an asset substrate
        bytes32[] memory s = new bytes32[](1);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        _grantSubstrates(s);

        _executePartialRevert(
            _repayWithATokensAction(C.USDC, 10e6, 0),
            HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseUnsupportedAsset.selector
        );
    }

    function test_UnsupportedAsset_MaxLtvWordDoesNotGrantAsset() public {
        _openPositionAWithUsdcDeposit();

        // only a MaxLtv word and WHYPE: the MaxLtv word must not make USDC repayable
        bytes32[] memory s = new bytes32[](2);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        s[1] = HyperlendSubstrateLib.encodeMaxLtv(0.5e18);
        _grantSubstrates(s);

        _executePartialRevert(
            _repayWithATokensAction(C.USDC, 10e6, 0),
            HyperlendRepayWithATokensFuse.HyperlendRepayWithATokensFuseUnsupportedAsset.selector
        );
    }

    function test_MaxLtvWordPresence_ChangesNothing() public {
        // same scenario twice via snapshot: with and without a MaxLtv word, the result is identical
        _openPositionAWithUsdcDeposit();
        uint256 snap = vm.snapshotState();

        _execute(_repayWithATokensAction(C.USDC, 15e6, 15e6));
        uint256 debtPlain = _debt(C.USDC);
        uint256 suppliedPlain = _supplied(C.USDC);

        vm.revertToState(snap);
        _grantSubstratesWithMaxLtv(0.3e18);
        _execute(_repayWithATokensAction(C.USDC, 15e6, 15e6));

        assertEq(_debt(C.USDC), debtPlain, "debt identical");
        assertEq(_supplied(C.USDC), suppliedPlain, "aToken identical");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Position A (WHYPE collateral, USDC debt) plus a separate USDC deposit of `USDC_DEPOSIT`
    function _openPositionAWithUsdcDeposit() internal {
        _openWhypeCollateralUsdcDebt(WHYPE_COLLATERAL, USDC_DEBT);
        _dealToVault(C.USDC, USDC_DEPOSIT);
        _execute(_supplyAction(C.USDC, USDC_DEPOSIT));
        assertApproxEqAbs(_supplied(C.USDC), USDC_DEPOSIT, ROUNDING_TOLERANCE, "USDC deposit");
        assertApproxEqAbs(_debt(C.USDC), USDC_DEBT, ROUNDING_TOLERANCE, "USDC debt");
    }

    /// @dev Reverts are asserted by selector; the errors carry arguments, so the selector is matched as a prefix
    function _executePartialRevert(FuseAction memory action_, bytes4 selector_) internal {
        vm.prank(ALPHA);
        vm.expectPartialRevert(selector_);
        vault.execute(_single(action_));
    }

    function _single(FuseAction memory a_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](1);
        r_[0] = a_;
    }
}
