// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction, PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {TransientStorageLib} from "../../../contracts/transient_storage/TransientStorageLib.sol";
import {HyperlendBorrowFuse} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendPositionLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @dev Test-only fuse that copies the transient outputs of a fuse into an event (transient storage belongs to the
///      vault, the test contract cannot tload it)
contract HyperlendBorrowOutputsProbeFuse {
    address public immutable VERSION;
    uint256 public immutable MARKET_ID;

    event TransientOutputs(bytes32[] outputs);

    constructor(uint256 marketId_) {
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    function probe(address fuse_) external {
        emit TransientOutputs(TransientStorageLib.getOutputs(fuse_));
    }
}

/// @notice Shared helpers of the borrow fork suites (no tests)
abstract contract HyperlendBorrowForkHelpers is HyperlendForkTestBase {
    uint256 internal constant WHYPE_COLLATERAL = 100e18;
    uint256 internal constant USDC_COLLATERAL = 10_000e6;
    /// @dev USDC margin put above / below a computed cap amount (1 USDC)
    uint256 internal constant USDC_MARGIN = 1e6;
    /// @dev WHYPE margin put above / below a computed cap amount (0.01 WHYPE)
    uint256 internal constant WHYPE_MARGIN = 1e16;

    /// @dev Hyperlend pool error (Aave V3 style, selector 0x6679996d) returned when the borrow would leave the position past the pool's liquidation threshold
    error HealthFactorLowerThanLiquidationThreshold();

    HyperlendBorrowOutputsProbeFuse internal probeFuse;

    function setUp() public virtual override {
        super.setUp();
        probeFuse = new HyperlendBorrowOutputsProbeFuse(ERC20_MARKET_ID);
        address[] memory fuses = new address[](1);
        fuses[0] = address(probeFuse);
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).addFuses(fuses);
    }

    /// @notice USDC amount whose USD value is `ltv_` of the supplied WHYPE collateral (independent arithmetic)
    function _usdcForLtv(uint256 ltv_) internal view returns (uint256) {
        return _amountForUsd(C.USDC, (_usdValue(C.WHYPE, _supplied(C.WHYPE)) * ltv_) / WAD);
    }

    /// @notice WHYPE amount whose USD value is `ltv_` of the supplied USDC collateral (independent arithmetic)
    function _whypeForLtv(uint256 ltv_) internal view returns (uint256) {
        return _amountForUsd(C.WHYPE, (_usdValue(C.USDC, _supplied(C.USDC)) * ltv_) / WAD);
    }

    function _single(FuseAction memory a_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](1);
        r_[0] = a_;
    }

    function _callExecute(FuseAction[] memory actions_) internal returns (bool ok_, bytes memory ret_) {
        vm.prank(ALPHA);
        (ok_, ret_) = address(vault).call(abi.encodeCall(PlasmaVault.execute, (actions_)));
    }

    function _selectorOf(bytes memory ret_) internal pure returns (bytes4 sel_) {
        require(ret_.length >= 4, "revert data too short");
        assembly {
            sel_ := mload(add(ret_, 32))
        }
    }

    function _args(bytes memory ret_) internal pure returns (bytes memory args_) {
        args_ = new bytes(ret_.length - 4);
        for (uint256 i; i < args_.length; ++i) {
            args_[i] = ret_[i + 4];
        }
    }

    /// @notice Executes `actions_`, expects `HyperlendLtvCapExceeded` carrying `expectedMaxLtv_` and a really exceeded cap
    function _expectCapRevert(FuseAction[] memory actions_, uint256 expectedMaxLtv_) internal {
        (bool ok, bytes memory ret) = _callExecute(actions_);
        assertFalse(ok, "borrow must be rejected");
        assertEq(_selectorOf(ret), HyperlendPositionLib.HyperlendLtvCapExceeded.selector, "cap selector");
        (uint256 debtUsd, uint256 collateralUsd, uint256 maxLtv) = abi.decode(_args(ret), (uint256, uint256, uint256));
        assertEq(maxLtv, expectedMaxLtv_, "effective cap in the error");
        assertGt(debtUsd * WAD, maxLtv * collateralUsd, "the rejected position really exceeds the cap");
    }

    function _expectCapRevert(FuseAction memory action_, uint256 expectedMaxLtv_) internal {
        _expectCapRevert(_single(action_), expectedMaxLtv_);
    }

    /// @notice Expects the Hyperlend pool's own `HealthFactorLowerThanLiquidationThreshold()` refusal (not our cap or substrate error)
    function _expectPoolRevert(FuseAction memory action_) internal {
        (bool ok, bytes memory ret) = _callExecute(_single(action_));
        assertFalse(ok, "pool must refuse");
        assertEq(ret.length, 4, "pool error has no arguments");
        assertEq(_selectorOf(ret), HealthFactorLowerThanLiquidationThreshold.selector, "pool LTV refusal selector");
    }

    /// @notice Expects `execute` to revert with exactly `revertData_` (selector and arguments)
    function _expectRevertData(FuseAction memory action_, bytes memory revertData_) internal {
        vm.prank(ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(_single(action_));
    }

    function _usdcBalance() internal view returns (uint256) {
        return IERC20(C.USDC).balanceOf(address(vault));
    }

    function _whypeBalance() internal view returns (uint256) {
        return IERC20(C.WHYPE).balanceOf(address(vault));
    }

    function _poolAllowance(address asset_) internal view returns (uint256) {
        return IERC20(asset_).allowance(address(vault), C.POOL);
    }

    /// @notice Runs `actions_` followed by the probe and returns the transient outputs of the borrow fuse
    function _executeAndReadOutputs(FuseAction[] memory actions_) internal returns (bytes32[] memory outputs_) {
        FuseAction[] memory all = new FuseAction[](actions_.length + 1);
        for (uint256 i; i < actions_.length; ++i) {
            all[i] = actions_[i];
        }
        all[actions_.length] = FuseAction(
            address(probeFuse),
            abi.encodeCall(HyperlendBorrowOutputsProbeFuse.probe, (address(borrowFuse)))
        );
        Vm.Log[] memory logs = _executeRecordLogs(all);
        bytes32 topic = keccak256("TransientOutputs(bytes32[])");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == topic) {
                return abi.decode(logs[i].data, (bytes32[]));
            }
        }
        revert("TransientOutputs event not found");
    }
}

/// @title HyperlendBorrowFuseForkTest
/// @notice IL-9776 T12. `HyperlendBorrowFuse` on a HyperEVM fork through `PlasmaVault.execute`, global cap 98%: borrow
///         and repay in both directions, the LTV cap matrix (substrate vs global), repay never blocked, transient
///         entry points and the asset list.
contract HyperlendBorrowFuseForkTest is HyperlendBorrowForkHelpers {
    function _forkBlock() internal pure override returns (uint256) {
        return 3;
    }

    // ------------------------------------------------------------------ K3: borrow and repay

    function test_BorrowRepayUsdcAgainstWhypeCollateral() public {
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 borrow = _usdcForLtv(0.2e18);
        assertGt(borrow, 10 * USDC_MARGIN, "borrow amount is meaningful");

        _execute(_borrowAction(C.USDC, borrow));
        assertApproxEqAbs(_debt(C.USDC), borrow, ROUNDING_TOLERANCE, "debt token balance after borrow");
        assertEq(_usdcBalance(), borrow, "borrowed USDC received");
        assertApproxEqAbs(_supplied(C.WHYPE), WHYPE_COLLATERAL, ROUNDING_TOLERANCE, "collateral untouched");

        uint256 half = borrow / 2;
        _execute(_repayAction(C.USDC, half));
        assertApproxEqAbs(_debt(C.USDC), borrow - half, ROUNDING_TOLERANCE, "debt after partial repay");
        assertEq(_usdcBalance(), borrow - half, "vault balance after partial repay");
        assertEq(_poolAllowance(C.USDC), 0, "pool allowance 0 after partial repay");

        // debt is 1 wei above nominal: top up the wallet, then repay the whole debt
        _dealToVault(C.USDC, borrow + USDC_MARGIN);
        uint256 debtBefore = _debt(C.USDC);
        _execute(_repayAction(C.USDC, type(uint256).max));
        assertEq(_debt(C.USDC), 0, "debt cleared by max repay");
        assertApproxEqAbs(
            _usdcBalance(),
            borrow + USDC_MARGIN - debtBefore,
            ROUNDING_TOLERANCE,
            "paid exactly the debt"
        );
        assertEq(_poolAllowance(C.USDC), 0, "pool allowance 0 after max repay (DA-09)");
    }

    function test_BorrowRepayWhypeAgainstUsdcCollateral() public {
        _openUsdcCollateral(USDC_COLLATERAL);
        uint256 borrow = _whypeForLtv(0.2e18);
        assertGt(borrow, 10 * WHYPE_MARGIN, "borrow amount is meaningful");

        _execute(_borrowAction(C.WHYPE, borrow));
        assertApproxEqAbs(_debt(C.WHYPE), borrow, ROUNDING_TOLERANCE, "debt token balance after borrow");
        assertEq(_whypeBalance(), borrow, "borrowed WHYPE received");
        assertApproxEqAbs(_supplied(C.USDC), USDC_COLLATERAL, ROUNDING_TOLERANCE, "collateral untouched");

        uint256 half = borrow / 2;
        _execute(_repayAction(C.WHYPE, half));
        assertApproxEqAbs(_debt(C.WHYPE), borrow - half, ROUNDING_TOLERANCE, "debt after partial repay");
        assertEq(_whypeBalance(), borrow - half, "vault balance after partial repay");
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance 0 after partial repay");

        _dealToVault(C.WHYPE, borrow + WHYPE_MARGIN);
        uint256 debtBefore = _debt(C.WHYPE);
        _execute(_repayAction(C.WHYPE, type(uint256).max));
        assertEq(_debt(C.WHYPE), 0, "debt cleared by max repay");
        assertApproxEqAbs(
            _whypeBalance(),
            borrow + WHYPE_MARGIN - debtBefore,
            ROUNDING_TOLERANCE,
            "paid exactly the debt"
        );
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance 0 after max repay (DA-09)");
    }

    // ------------------------------------------------------------------ K5: cap matrix (global 98%)

    /// @dev substrate 30% with global 98% -> 30% applies (USDC debt, WHYPE collateral)
    function test_Cap_SubstrateThirtyPercentAppliesWithGlobal98() public {
        _grantSubstratesWithMaxLtv(0.3e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 capAmount = _usdcForLtv(0.3e18);

        _expectCapRevert(_borrowAction(C.USDC, capAmount + USDC_MARGIN), 0.3e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");
        assertEq(_usdcBalance(), 0, "no USDC left the pool");

        _execute(_borrowAction(C.USDC, capAmount - USDC_MARGIN));
        assertApproxEqAbs(_debt(C.USDC), capAmount - USDC_MARGIN, ROUNDING_TOLERANCE, "just under the cap passes");
    }

    /// @dev same cap in the other direction (WHYPE debt, USDC collateral)
    function test_Cap_SubstrateThirtyPercentAppliesToWhypeBorrow() public {
        _grantSubstratesWithMaxLtv(0.3e18);
        _openUsdcCollateral(USDC_COLLATERAL);
        uint256 capAmount = _whypeForLtv(0.3e18);

        _expectCapRevert(_borrowAction(C.WHYPE, capAmount + WHYPE_MARGIN), 0.3e18);
        assertEq(_debt(C.WHYPE), 0, "debt unchanged after rejection");

        _execute(_borrowAction(C.WHYPE, capAmount - WHYPE_MARGIN));
        assertApproxEqAbs(_debt(C.WHYPE), capAmount - WHYPE_MARGIN, ROUNDING_TOLERANCE, "just under the cap passes");
    }

    /// @dev two MaxLtv substrates (20%, 40%) -> the lower one applies
    function test_Cap_TwoSubstratesLowerApplies() public {
        bytes32[] memory s = new bytes32[](4);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        s[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        s[2] = HyperlendSubstrateLib.encodeMaxLtv(0.4e18);
        s[3] = HyperlendSubstrateLib.encodeMaxLtv(0.2e18);
        _grantSubstrates(s);
        _openWhypeCollateral(WHYPE_COLLATERAL);

        // 30% is under the 40% substrate but above the 20% one
        _expectCapRevert(_borrowAction(C.USDC, _usdcForLtv(0.3e18)), 0.2e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        uint256 under = _usdcForLtv(0.2e18) - USDC_MARGIN;
        _execute(_borrowAction(C.USDC, under));
        assertApproxEqAbs(_debt(C.USDC), under, ROUNDING_TOLERANCE, "just under the lower cap passes");
    }

    /// @dev MaxLtv 0 -> every borrow is rejected; replacing it with 30% lets the same borrow through
    function test_Cap_MaxLtvZeroRejectsEveryBorrow() public {
        _grantSubstratesWithMaxLtv(0);
        _openWhypeCollateral(WHYPE_COLLATERAL);

        _expectCapRevert(_borrowAction(C.USDC, USDC_MARGIN), 0);
        _expectCapRevert(_borrowAction(C.USDC, _usdcForLtv(0.01e18)), 0);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejections");

        _grantSubstratesWithMaxLtv(0.3e18);
        _execute(_borrowAction(C.USDC, _usdcForLtv(0.01e18)));
        assertApproxEqAbs(_debt(C.USDC), _usdcForLtv(0.01e18), ROUNDING_TOLERANCE, "same borrow passes under 30%");
    }

    /// @dev malformed MaxLtv word (reserved bit set) with debt -> revert by selector; canonical word passes
    function test_Cap_MalformedMaxLtvWordReverts() public {
        bytes32 malformed = bytes32((uint256(1) << 248) | (uint256(1) << 100) | uint256(0.3e18));
        _grantSubstratesWithRawWord(malformed);
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 amount = _usdcForLtv(0.1e18);

        _expectRevertData(
            _borrowAction(C.USDC, amount),
            abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector, malformed)
        );
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        _grantSubstratesWithMaxLtv(0.3e18);
        _execute(_borrowAction(C.USDC, amount));
        assertApproxEqAbs(_debt(C.USDC), amount, ROUNDING_TOLERANCE, "canonical word passes");
    }

    /// @dev global 98% and no substrate: the pool's own limit applies, the refusal is not our cap error
    function test_Cap_NoSubstrateGlobal98PoolLimitApplies() public {
        _openWhypeCollateral(WHYPE_COLLATERAL);

        // 90% of the collateral value is above the pool's own limits and under our 98%: the pool refuses with its own error
        uint256 above = _usdcForLtv(0.9e18);
        _expectPoolRevert(_borrowAction(C.USDC, above));
        assertEq(_debt(C.USDC), 0, "debt unchanged after the pool refusal");

        // 50% is under the pool LTV and under 98%
        uint256 under = _usdcForLtv(0.5e18);
        _execute(_borrowAction(C.USDC, under));
        assertApproxEqAbs(_debt(C.USDC), under, ROUNDING_TOLERANCE, "borrow under the pool limit passes");
    }

    // ------------------------------------------------------------------ K6: repay is never blocked

    /// @dev after a price drop above the cap a new borrow is rejected, repay works, allowance ends at 0
    function test_PriceMoveAboveCap_BorrowRejectedRepayWorks() public {
        _grantSubstratesWithMaxLtv(0.3e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 borrow = _usdcForLtv(0.25e18);
        _execute(_borrowAction(C.USDC, borrow));

        uint256 hypePrice = _price8(C.WHYPE);
        _mockBothPrices(C.WHYPE, hypePrice / 2); // 25% -> ~50% LTV, above the 30% cap, under the pool LTV

        uint256 debtBefore = _debt(C.USDC);
        _expectCapRevert(_borrowAction(C.USDC, USDC_MARGIN), 0.3e18);
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged after rejection");

        // twin: with the price back the same small borrow is under the cap and passes
        vm.clearMockedCalls();
        _execute(_borrowAction(C.USDC, USDC_MARGIN));
        assertApproxEqAbs(_debt(C.USDC), debtBefore + USDC_MARGIN, ROUNDING_TOLERANCE, "borrow under cap passes");

        // above the cap again: repay is not blocked, partial and full
        _mockBothPrices(C.WHYPE, hypePrice / 2);
        _expectCapRevert(_borrowAction(C.USDC, USDC_MARGIN), 0.3e18);
        _dealToVault(C.USDC, borrow + 2 * USDC_MARGIN);
        _execute(_repayAction(C.USDC, borrow / 2));
        assertApproxEqAbs(_debt(C.USDC), borrow + USDC_MARGIN - borrow / 2, ROUNDING_TOLERANCE, "partial repay works");
        assertEq(_poolAllowance(C.USDC), 0, "allowance 0 after partial repay");

        _dealToVault(C.USDC, borrow + 2 * USDC_MARGIN);
        _execute(_repayAction(C.USDC, type(uint256).max));
        assertEq(_debt(C.USDC), 0, "full repay works above the cap");
        assertEq(_poolAllowance(C.USDC), 0, "allowance 0 after max repay (DA-09)");
    }

    /// @dev repay also works while the MaxLtv word is malformed, a borrow does not
    function test_RepayWorksWithMalformedMaxLtvWord() public {
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 borrow = _usdcForLtv(0.25e18);
        _execute(_borrowAction(C.USDC, borrow));

        bytes32 malformed = bytes32((uint256(1) << 248) | (uint256(1) << 100) | uint256(0.3e18));
        _grantSubstratesWithRawWord(malformed);
        _expectRevertData(
            _borrowAction(C.USDC, USDC_MARGIN),
            abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector, malformed)
        );

        _execute(_repayAction(C.USDC, borrow / 2));
        assertApproxEqAbs(_debt(C.USDC), borrow - borrow / 2, ROUNDING_TOLERANCE, "partial repay works");

        _dealToVault(C.USDC, borrow + USDC_MARGIN);
        _execute(_repayAction(C.USDC, type(uint256).max));
        assertEq(_debt(C.USDC), 0, "full repay works");
        assertEq(_poolAllowance(C.USDC), 0, "allowance 0 after max repay");
    }

    // ------------------------------------------------------------------ transient

    function test_Transient_EnterAboveCapRejectedUnderCapPasses() public {
        _grantSubstratesWithMaxLtv(0.3e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 capAmount = _usdcForLtv(0.3e18);

        _expectCapRevert(_borrowTransientActions(C.USDC, capAmount + USDC_MARGIN), 0.3e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        uint256 under = capAmount - USDC_MARGIN;
        bytes32[] memory outputs = _executeAndReadOutputs(_borrowTransientActions(C.USDC, under));
        assertEq(outputs.length, 2, "outputs length");
        assertEq(address(uint160(uint256(outputs[0]))), C.USDC, "output asset");
        assertEq(uint256(outputs[1]), under, "output amount");
        assertApproxEqAbs(_debt(C.USDC), under, ROUNDING_TOLERANCE, "debt after transient borrow");
        assertEq(_usdcBalance(), under, "borrowed USDC received");
    }

    function test_Transient_ExitPassesAboveCap() public {
        _grantSubstratesWithMaxLtv(0.3e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 borrow = _usdcForLtv(0.25e18);
        _execute(_borrowAction(C.USDC, borrow));

        _mockBothPrices(C.WHYPE, _price8(C.WHYPE) / 2); // above the 30% cap now
        _expectCapRevert(_borrowAction(C.USDC, USDC_MARGIN), 0.3e18);

        uint256 half = borrow / 2;
        bytes32[] memory outputs = _executeAndReadOutputs(_repayTransientActions(C.USDC, half));
        assertEq(outputs.length, 2, "outputs length");
        assertEq(address(uint160(uint256(outputs[0]))), C.USDC, "output asset");
        assertEq(uint256(outputs[1]), half, "output repaid amount");
        assertApproxEqAbs(_debt(C.USDC), borrow - half, ROUNDING_TOLERANCE, "debt after transient repay");
        assertEq(_poolAllowance(C.USDC), 0, "allowance 0 after transient repay");
    }

    // ------------------------------------------------------------------ K7: asset list

    function test_UnsupportedAssetRejectedForEnterAndExit() public {
        address foreign = address(0xBEEF);
        _openWhypeCollateral(WHYPE_COLLATERAL);

        _expectRevertData(
            _borrowAction(foreign, 1),
            abi.encodeWithSelector(HyperlendBorrowFuse.HyperlendBorrowFuseUnsupportedAsset.selector, "enter", foreign)
        );
        _expectRevertData(
            _repayAction(foreign, 1),
            abi.encodeWithSelector(HyperlendBorrowFuse.HyperlendBorrowFuseUnsupportedAsset.selector, "exit", foreign)
        );

        // twin: granted asset passes for both
        uint256 amount = _usdcForLtv(0.1e18);
        _execute(_borrowAction(C.USDC, amount));
        _execute(_repayAction(C.USDC, amount / 2));
        assertApproxEqAbs(
            _debt(C.USDC),
            amount - amount / 2,
            ROUNDING_TOLERANCE,
            "granted asset borrow and repay work"
        );
    }
}

/// @title HyperlendBorrowFuseGlobalCapForkTest
/// @notice IL-9776 T12. Same fuse with a GLOBAL cap of 30% (own fork block): global alone, and substrate vs global.
contract HyperlendBorrowFuseGlobalCapForkTest is HyperlendBorrowForkHelpers {
    function _forkBlock() internal pure override returns (uint256) {
        return 13;
    }

    function _globalMaxLtv() internal pure override returns (uint256) {
        return 0.3e18;
    }

    /// @dev global 30% without a MaxLtv substrate -> 30%
    function test_Cap_GlobalThirtyPercentWithoutSubstrate() public {
        _openWhypeCollateral(WHYPE_COLLATERAL);
        uint256 capAmount = _usdcForLtv(0.3e18);

        _expectCapRevert(_borrowAction(C.USDC, capAmount + USDC_MARGIN), 0.3e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        _execute(_borrowAction(C.USDC, capAmount - USDC_MARGIN));
        assertApproxEqAbs(_debt(C.USDC), capAmount - USDC_MARGIN, ROUNDING_TOLERANCE, "just under the cap passes");
    }

    /// @dev substrate 50% with global 30% -> clipped to 30%
    function test_Cap_SubstrateFiftyClippedToGlobalThirty() public {
        _grantSubstratesWithMaxLtv(0.5e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);

        // 40% would pass the 50% substrate but exceeds the global 30%
        _expectCapRevert(_borrowAction(C.USDC, _usdcForLtv(0.4e18)), 0.3e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        uint256 under = _usdcForLtv(0.3e18) - USDC_MARGIN;
        _execute(_borrowAction(C.USDC, under));
        assertApproxEqAbs(_debt(C.USDC), under, ROUNDING_TOLERANCE, "just under the clipped cap passes");
    }

    /// @dev substrate 10% with global 30% -> the lower substrate applies
    function test_Cap_SubstrateTenBelowGlobalThirty() public {
        _grantSubstratesWithMaxLtv(0.1e18);
        _openWhypeCollateral(WHYPE_COLLATERAL);

        _expectCapRevert(_borrowAction(C.USDC, _usdcForLtv(0.2e18)), 0.1e18);
        assertEq(_debt(C.USDC), 0, "debt unchanged after rejection");

        uint256 under = _usdcForLtv(0.1e18) - USDC_MARGIN;
        _execute(_borrowAction(C.USDC, under));
        assertApproxEqAbs(_debt(C.USDC), under, ROUNDING_TOLERANCE, "just under the substrate cap passes");
    }
}
