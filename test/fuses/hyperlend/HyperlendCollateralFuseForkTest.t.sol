// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {ZeroBalanceFuse} from "../../../contracts/fuses/ZeroBalanceFuse.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {DataType} from "../../../contracts/libraries/TypeConversionLib.sol";
import {TransientStorageParamTypes} from "../../../contracts/transient_storage/TransientStorageLib.sol";
import {
    TransientStorageMapperFuse,
    TransientStorageMapperEnterData,
    TransientStorageMapperItem
} from "../../../contracts/fuses/transient_storage/TransientStorageMapperFuse.sol";
import {HyperlendCollateralFuse} from "../../../contracts/fuses/hyperlend/HyperlendCollateralFuse.sol";
import {HyperlendPositionLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @title HyperlendCollateralFuseForkTest
/// @notice IL-9776 T13. Fork suite of `HyperlendCollateralFuse`: enable and disable, the LTV cap after a disable,
///         the transient variants and the USDC buffer recipe (supply and disable the flag in one `execute`).
/// @dev The cap is moved with a canonical MaxLtv substrate built from the test's own arithmetic: `_threshold` is the
///      smallest cap at which the position passes (`ceil(D * 1e18 / C)`), `_threshold - 1` is the largest cap at which
///      it is rejected. No prices are mocked and no time is moved.
contract HyperlendCollateralFuseForkTest is HyperlendForkTestBase {
    uint256 internal constant WHYPE_AMOUNT = 100e18;
    uint256 internal constant BUFFER = 1_000e6;

    function _forkBlock() internal pure override returns (uint256) {
        return 4;
    }

    // ------------------------------------------------------------------ K3

    /// @notice K3: WHYPE flag off and on again through the fuse, supply untouched
    function test_K3_enableAndDisable_whype() public {
        _openWhypeCollateral(WHYPE_AMOUNT);
        uint256 supplied = _supplied(C.WHYPE);
        assertTrue(_collateralFlag(C.WHYPE), "first supply turns the flag on");

        _execute(_disableCollateralAction(C.WHYPE));
        assertFalse(_collateralFlag(C.WHYPE), "flag off after exit");
        assertEq(_supplied(C.WHYPE), supplied, "supply untouched by the disable");

        _execute(_enableCollateralAction(C.WHYPE));
        assertTrue(_collateralFlag(C.WHYPE), "flag on after enter");
        assertEq(_supplied(C.WHYPE), supplied, "supply untouched by the enable");
    }

    /// @notice K3: the same for USDC
    function test_K3_enableAndDisable_usdc() public {
        _openUsdcCollateral(BUFFER);
        uint256 supplied = _supplied(C.USDC);
        assertTrue(_collateralFlag(C.USDC), "first supply turns the flag on");

        _execute(_disableCollateralAction(C.USDC));
        assertFalse(_collateralFlag(C.USDC), "flag off after exit");
        assertEq(_supplied(C.USDC), supplied, "supply untouched by the disable");

        _execute(_enableCollateralAction(C.USDC));
        assertTrue(_collateralFlag(C.USDC), "flag on after enter");
        assertEq(_supplied(C.USDC), supplied, "supply untouched by the enable");
    }

    // ------------------------------------------------------------------ K5

    /// @notice K5: disabling a collateral-flagged USDC supply above the cap is rejected and the flag stays on
    function test_K5_disableAboveCap_rejected_flagUnchanged() public {
        _openFlaggedUsdcPosition();
        uint256 cap = _threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE)));
        _grantSubstratesWithMaxLtv(cap - 1);
        uint256 usdcSupplied = _supplied(C.USDC);

        _expectRevertPartial(_disableCollateralAction(C.USDC), HyperlendPositionLib.HyperlendLtvCapExceeded.selector);

        assertTrue(_collateralFlag(C.USDC), "flag unchanged after the rejection");
        assertEq(_supplied(C.USDC), usdcSupplied, "supply unchanged after the rejection");
    }

    /// @notice K5 twin: the same disable at the threshold cap passes
    function test_K5_disableAtCap_passes() public {
        _openFlaggedUsdcPosition();
        uint256 cap = _threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE)));
        _grantSubstratesWithMaxLtv(cap);

        _execute(_disableCollateralAction(C.USDC));

        assertFalse(_collateralFlag(C.USDC), "USDC flag off");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE flag untouched");
    }

    /// @notice K5: without debt the cap does not act, a disable passes even with `MaxLtv = 0`
    function test_K5_noDebt_disablePassesWithZeroMaxLtv() public {
        _openWhypeCollateral(WHYPE_AMOUNT);
        assertEq(_debt(C.USDC) + _debt(C.WHYPE), 0, "no debt");
        _grantSubstratesWithMaxLtv(0);

        _execute(_disableCollateralAction(C.WHYPE));

        assertFalse(_collateralFlag(C.WHYPE), "flag off");
        assertApproxEqAbs(_supplied(C.WHYPE), WHYPE_AMOUNT, ROUNDING_TOLERANCE, "supply kept");
    }

    // ------------------------------------------------------------------ K6

    /// @notice K6: enabling collateral is never blocked by the cap, also when the position is above it
    function test_K6_enableAboveCap_passes() public {
        _openPositionWithUnflaggedBuffer();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))) - 1);
        assertFalse(_collateralFlag(C.USDC), "buffer flag off");

        _execute(_enableCollateralAction(C.USDC));

        assertTrue(_collateralFlag(C.USDC), "flag on");
    }

    /// @notice K6: a malformed MaxLtv word with debt does not block an enable (the cap is not read), but blocks a disable
    function test_K6_enableWithMalformedMaxLtv_passes_exitReverts() public {
        _openPositionWithUnflaggedBuffer();
        bytes32 malformed = bytes32(uint256(HyperlendSubstrateLib.encodeMaxLtv(0.5e18)) | (uint256(1) << 100));
        _grantSubstratesWithRawWord(malformed);

        _execute(_enableCollateralAction(C.USDC));
        assertTrue(_collateralFlag(C.USDC), "enable passes with a malformed word");

        _expectRevertPartial(
            _disableCollateralAction(C.USDC),
            HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector
        );
        assertTrue(_collateralFlag(C.USDC), "flag unchanged after the rejected disable");
    }

    // ------------------------------------------------------------------ transient

    /// @notice enterTransient passes above the cap
    function test_Transient_enterAboveCap_passes() public {
        _openPositionWithUnflaggedBuffer();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))) - 1);

        _execute(_enableCollateralTransientActions(C.USDC));

        assertTrue(_collateralFlag(C.USDC), "flag on");
    }

    /// @notice exitTransient above the cap is rejected
    function test_Transient_exitAboveCap_rejected() public {
        _openFlaggedUsdcPosition();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))) - 1);

        _expectRevertPartial(
            _disableCollateralTransientActions(C.USDC),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertTrue(_collateralFlag(C.USDC), "flag unchanged");
    }

    /// @notice exitTransient twin: at the threshold cap it passes
    function test_Transient_exitAtCap_passes() public {
        _openFlaggedUsdcPosition();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))));

        _execute(_disableCollateralTransientActions(C.USDC));

        assertFalse(_collateralFlag(C.USDC), "flag off");
    }

    /// @notice The transient outputs hold the asset. Inputs of `exitTransient` are overwritten from the OUTPUT of
    ///         `enterTransient` through the mapper fuse: enter(USDC), inputs reset to WHYPE, output mapped to input,
    ///         exit disables USDC (not WHYPE), so output[0] of enterTransient was the USDC address.
    function test_Transient_outputsCarryTheAsset() public {
        _openWhypeCollateral(WHYPE_AMOUNT);
        _openUsdcCollateral(BUFFER);
        TransientStorageMapperFuse mapper = new TransientStorageMapperFuse();
        address[] memory fuses = new address[](1);
        fuses[0] = address(mapper);
        vm.startPrank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).addFuses(fuses);
        PlasmaVaultGovernance(address(vault)).addBalanceFuse(
            IporFusionMarkets.ZERO_BALANCE_MARKET,
            address(new ZeroBalanceFuse(IporFusionMarkets.ZERO_BALANCE_MARKET))
        );
        vm.stopPrank();

        TransientStorageMapperItem[] memory items = new TransientStorageMapperItem[](1);
        items[0] = TransientStorageMapperItem({
            paramType: TransientStorageParamTypes.OUTPUTS_BY_FUSE,
            dataFromAddress: address(collateralFuse),
            dataFromIndex: 0,
            dataFromType: DataType.ADDRESS,
            dataFromDecimals: 0,
            dataToAddress: address(collateralFuse),
            dataToIndex: 0,
            dataToType: DataType.ADDRESS,
            dataToDecimals: 0
        });

        FuseAction[] memory actions = new FuseAction[](5);
        FuseAction[] memory enterUsdc = _enableCollateralTransientActions(C.USDC);
        actions[0] = enterUsdc[0];
        actions[1] = enterUsdc[1];
        actions[2] = _setInputsAction(address(collateralFuse), _words(C.WHYPE));
        actions[3] = FuseAction(
            address(mapper),
            abi.encodeCall(TransientStorageMapperFuse.enter, (TransientStorageMapperEnterData(items)))
        );
        actions[4] = FuseAction(address(collateralFuse), abi.encodeWithSignature("exitTransient()"));
        _execute(actions);

        assertFalse(_collateralFlag(C.USDC), "exit ran on the output of enterTransient (USDC)");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE untouched: the input was overwritten by the mapped output");
    }

    // ------------------------------------------------------------------ USDC buffer recipe

    /// @notice Z4 recipe under the cap: supply USDC and disable its flag in one execute; the buffer carries no flag and
    ///         the LTV is unchanged
    function test_Buffer_recipeUnderCap() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        uint256 collateralBefore = _usdValue(C.WHYPE, _supplied(C.WHYPE));
        uint256 ltvBefore = _threshold(collateralBefore);
        uint256 debtBefore = _debt(C.USDC);

        _dealToVault(C.USDC, BUFFER);
        _execute(_bufferBatch(BUFFER));

        assertApproxEqAbs(_supplied(C.USDC), BUFFER, ROUNDING_TOLERANCE, "buffer supplied");
        assertFalse(_collateralFlag(C.USDC), "buffer without the flag");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE flag kept");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertEq(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))), ltvBefore, "LTV unchanged");
    }

    /// @notice Regression above the cap: a fresh USDC supply that turned the flag on by itself plus the disable is
    ///         reverted entirely, nothing is supplied
    function test_Buffer_freshSupplyAndDisable_aboveCap_revertsEntirely() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        uint256 cap = _threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE)));
        _grantSubstratesWithMaxLtv(cap - 1);

        _dealToVault(C.USDC, BUFFER);
        _expectRevertPartial(_bufferBatch(BUFFER), HyperlendPositionLib.HyperlendLtvCapExceeded.selector);

        assertEq(_supplied(C.USDC), 0, "no USDC aTokens");
        assertFalse(_collateralFlag(C.USDC), "flag unchanged");
        assertEq(IERC20Like(C.USDC).balanceOf(address(vault)), BUFFER, "USDC stays in the vault wallet");
    }

    /// @notice Twin: the same batch at the threshold cap passes
    function test_Buffer_freshSupplyAndDisable_atCap_passes() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))));

        _dealToVault(C.USDC, BUFFER);
        _execute(_bufferBatch(BUFFER));

        assertApproxEqAbs(_supplied(C.USDC), BUFFER, ROUNDING_TOLERANCE, "buffer supplied");
        assertFalse(_collateralFlag(C.USDC), "buffer without the flag");
    }

    /// @notice After a partial repay the same batch passes under the cap that rejected it
    function test_Buffer_freshSupplyAndDisable_afterRepay_passes() public {
        uint256 debt = _debtAmount();
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, debt);
        uint256 cap = _threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE)));
        _grantSubstratesWithMaxLtv(cap - 1);

        _dealToVault(C.USDC, BUFFER);
        _expectRevertPartial(_bufferBatch(BUFFER), HyperlendPositionLib.HyperlendLtvCapExceeded.selector);

        _execute(_repayAction(C.USDC, debt / 2));
        assertLt(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))), cap - 1, "LTV now under the cap");

        _dealToVault(C.USDC, BUFFER);
        _execute(_bufferBatch(BUFFER));

        assertApproxEqAbs(_supplied(C.USDC), BUFFER, ROUNDING_TOLERANCE, "buffer supplied");
        assertFalse(_collateralFlag(C.USDC), "buffer without the flag");
    }

    /// @notice After adding collateral the same batch passes under the cap that rejected it
    function test_Buffer_freshSupplyAndDisable_afterAddedCollateral_passes() public {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        uint256 cap = _threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE)));
        _grantSubstratesWithMaxLtv(cap - 1);

        _dealToVault(C.USDC, BUFFER);
        _expectRevertPartial(_bufferBatch(BUFFER), HyperlendPositionLib.HyperlendLtvCapExceeded.selector);

        _dealToVault(C.WHYPE, WHYPE_AMOUNT);
        _execute(_supplyAction(C.WHYPE, WHYPE_AMOUNT));
        assertLt(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))), cap - 1, "LTV now under the cap");

        _dealToVault(C.USDC, BUFFER);
        _execute(_bufferBatch(BUFFER));

        assertApproxEqAbs(_supplied(C.USDC), BUFFER, ROUNDING_TOLERANCE, "buffer supplied");
        assertFalse(_collateralFlag(C.USDC), "buffer without the flag");
    }

    /// @notice Topping up an existing non-flagged buffer with a plain supply passes above the cap and the pool keeps
    ///         the flag off (the flag is switched on only by the first supply from a zero balance)
    function test_Buffer_topUpPlainSupply_aboveCap_passes_flagStaysOff() public {
        _openPositionWithUnflaggedBuffer();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))) - 1);
        uint256 before_ = _supplied(C.USDC);
        assertGt(before_, 0, "buffer exists");

        _dealToVault(C.USDC, BUFFER);
        _execute(_supplyAction(C.USDC, BUFFER));

        assertApproxEqAbs(_supplied(C.USDC), before_ + BUFFER, ROUNDING_TOLERANCE, "buffer topped up");
        assertFalse(_collateralFlag(C.USDC), "the pool keeps the flag off when the balance was already above zero");
    }

    // ------------------------------------------------------------------ characterisation

    /// @notice Above the cap a disable of an asset whose flag is already off is rejected (the cap is checked anyway)
    function test_Characterisation_disableWithFlagAlreadyOff_aboveCap_rejected() public {
        _openPositionWithUnflaggedBuffer();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))) - 1);

        _expectRevertPartial(_disableCollateralAction(C.USDC), HyperlendPositionLib.HyperlendLtvCapExceeded.selector);

        assertFalse(_collateralFlag(C.USDC), "flag still off");
    }

    /// @notice Twin: the same no-op disable at the threshold cap passes
    function test_Characterisation_disableWithFlagAlreadyOff_atCap_passes() public {
        _openPositionWithUnflaggedBuffer();
        _grantSubstratesWithMaxLtv(_threshold(_usdValue(C.WHYPE, _supplied(C.WHYPE))));

        _execute(_disableCollateralAction(C.USDC));

        assertFalse(_collateralFlag(C.USDC), "flag still off");
    }

    // ------------------------------------------------------------------ K7

    /// @notice K7: an asset that is not a granted substrate is rejected for enter and exit; granting it makes both pass
    function test_K7_assetOutsideTheList_rejected_grantedPasses() public {
        _openWhypeCollateral(WHYPE_AMOUNT);
        _openUsdcCollateral(BUFFER);

        bytes32[] memory onlyWhype = new bytes32[](1);
        onlyWhype[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        _grantSubstrates(onlyWhype);

        _expectRevertPartial(
            _enableCollateralAction(C.USDC),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        _expectRevertPartial(
            _disableCollateralAction(C.USDC),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        _expectRevertPartial(
            _enableCollateralTransientActions(C.USDC),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        _expectRevertPartial(
            _disableCollateralTransientActions(C.USDC),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        assertTrue(_collateralFlag(C.USDC), "flag unchanged by the rejections");

        _grantSubstratesWithMaxLtv(0.9e18);
        _execute(_disableCollateralAction(C.USDC));
        assertFalse(_collateralFlag(C.USDC), "granted asset: disable passes");
        _execute(_enableCollateralAction(C.USDC));
        assertTrue(_collateralFlag(C.USDC), "granted asset: enable passes");
    }

    /// @notice K7: an address that was never a substrate is rejected
    function test_K7_unknownAddress_rejected() public {
        _openWhypeCollateral(WHYPE_AMOUNT);
        address unknown = address(0xdead);

        _expectRevertPartial(
            _enableCollateralAction(unknown),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        _expectRevertPartial(
            _disableCollateralAction(unknown),
            HyperlendCollateralFuse.HyperlendCollateralFuseUnsupportedAsset.selector
        );
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE flag unchanged");
    }

    // ------------------------------------------------------------------ revert helpers

    /// @dev The cap and substrate errors carry arguments, so the selector is matched as a prefix of the revert data
    function _expectRevertPartial(FuseAction[] memory actions_, bytes4 selector_) internal {
        vm.prank(ALPHA);
        vm.expectPartialRevert(selector_);
        vault.execute(actions_);
    }

    function _expectRevertPartial(FuseAction memory action_, bytes4 selector_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _expectRevertPartial(actions, selector_);
    }

    // ------------------------------------------------------------------ positions

    /// @dev Debt of 30% of the WHYPE collateral value, in USDC units
    function _debtAmount() internal view returns (uint256) {
        return _usdToUnderlying((_usdValue(C.WHYPE, WHYPE_AMOUNT) * 3) / 10);
    }

    /// @dev WHYPE collateral, USDC debt, plus a USDC supply that is collateral-flagged (first supply turns it on)
    function _openFlaggedUsdcPosition() internal {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        _dealToVault(C.USDC, BUFFER);
        _execute(_supplyAction(C.USDC, BUFFER));
        assertTrue(_collateralFlag(C.USDC), "USDC supply is collateral-flagged");
    }

    /// @dev WHYPE collateral, USDC debt, and a USDC buffer without the flag (built with the recipe under the cap)
    function _openPositionWithUnflaggedBuffer() internal {
        _openWhypeCollateralUsdcDebt(WHYPE_AMOUNT, _debtAmount());
        _dealToVault(C.USDC, BUFFER);
        _execute(_bufferBatch(BUFFER));
        assertFalse(_collateralFlag(C.USDC), "buffer without the flag");
        assertGt(_supplied(C.USDC), 0, "buffer supplied");
    }

    /// @dev One execute: supply USDC, then disable the USDC collateral flag
    function _bufferBatch(uint256 amount_) internal view returns (FuseAction[] memory a_) {
        a_ = new FuseAction[](2);
        a_[0] = _supplyAction(C.USDC, amount_);
        a_[1] = _disableCollateralAction(C.USDC);
    }

    // ------------------------------------------------------------------ independent arithmetic

    /// @dev Smallest cap (WAD) at which the position passes: `ceil(D * 1e18 / C)`, with D the vault debt in USD rounded
    ///      up per asset and `collateralUsd_` the collateral-flagged supply in USD (rounded down per asset). `cap - 1`
    ///      is rejected, because `D * 1e18 > (cap - 1) * C`.
    function _threshold(uint256 collateralUsd_) internal view returns (uint256 cap_) {
        cap_ = Math.ceilDiv(_debtUsdRoundedUp() * WAD, collateralUsd_);
        assertGt(cap_, 1, "threshold is meaningful");
        assertLe(cap_, 0.98e18, "threshold below the global cap");
    }

    function _debtUsdRoundedUp() internal view returns (uint256 usd_) {
        usd_ =
            Math.ceilDiv(_debt(C.WHYPE) * _price8(C.WHYPE) * WAD, 10 ** WHYPE_DECIMALS * 1e8) +
            Math.ceilDiv(_debt(C.USDC) * _price8(C.USDC) * WAD, 10 ** USDC_DECIMALS * 1e8);
    }

    function _words(address asset_) internal pure returns (bytes32[] memory w_) {
        w_ = new bytes32[](1);
        w_[0] = bytes32(uint256(uint160(asset_)));
    }
}

interface IERC20Like {
    function balanceOf(address account_) external view returns (uint256);
}
