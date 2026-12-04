// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendPositionLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {IHyperlendPool} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPool.sol";
import {Erc4626SupplyFuse, Erc4626SupplyFuseEnterData} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @title HyperlendInstantWithdrawForkTest
/// @notice IL-9776 T16. A user redemption (`withdraw` / `redeem` as USER) that pulls USDC out of Hyperlend in the
///         same transaction through `HyperlendSupplyFuse.instantWithdraw` (K8), on a HyperEVM fork.
/// @dev The instant-withdraw list is `[Hyperlend USDC entry, ...]`; a second source (test `MockERC4626` over USDC
///      through the existing `Erc4626SupplyFuse`, market `ERC4626_0001`) is added in `setUp`, its entry is placed
///      after the Hyperlend one by `_configureEntries`. Expected values come from the test's own arithmetic.
///      Cap scenario (collateral-flagged USDC buffer): WHYPE collateral C, a USDC buffer of 0.6 C (flagged), a USDC
///      debt of 0.4 C and MaxLtv 0.3. LTV before: 0.4 / 1.6 = 0.25; pulling 0.4 C of the buffer leaves
///      0.4 / 1.2 = 0.333 (above the cap), pulling 0.2 C leaves 0.4 / 1.4 = 0.286 (under it).
contract HyperlendInstantWithdrawForkTest is HyperlendForkTestBase {
    uint256 internal constant SECOND_MARKET_ID = IporFusionMarkets.ERC4626_0001;
    uint256 internal constant WHYPE_COLLATERAL = 100e18;
    uint256 internal constant CAP = 0.3e18;
    /// @dev PlasmaVault pulls `WITHDRAW_FROM_MARKETS_OFFSET` (10 wei) above the gap on `withdraw`; margin for ray rounding
    uint256 internal constant PULL_TOLERANCE = 30;

    /// @dev Same signature as `PlasmaVaultMarketsLib.InstantWithdrawalFuseFailed`, used with `vm.expectEmit`
    event InstantWithdrawalFuseFailed(address fuse, uint256 index, bytes4 errorSelector);

    MockERC4626 internal secondSource;
    Erc4626SupplyFuse internal erc4626SupplyFuse;
    Erc4626BalanceFuse internal erc4626BalanceFuse;

    function _forkBlock() internal pure override returns (uint256) {
        return 7;
    }

    function setUp() public override {
        super.setUp();

        secondSource = new MockERC4626(IERC20(C.USDC), "Second source USDC", "s2USDC");
        erc4626SupplyFuse = new Erc4626SupplyFuse(SECOND_MARKET_ID);
        erc4626BalanceFuse = new Erc4626BalanceFuse(SECOND_MARKET_ID);

        address[] memory fuses = new address[](1);
        fuses[0] = address(erc4626SupplyFuse);
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(address(secondSource));

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.addBalanceFuse(SECOND_MARKET_ID, address(erc4626BalanceFuse));
        gov.grantMarketSubstrates(SECOND_MARKET_ID, substrates);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ K8: redemption pulls from Hyperlend

    function test_Withdraw_PullsUsdcFromHyperlendInSameTransaction() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        _configureEntries(_one(C.USDC), false);
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 4_000e6, "idle before");

        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 gasBefore = gasleft();
        vm.prank(USER);
        vault.withdraw(7_000e6, USER, USER);
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint("redeem gas: withdraw pulling USDC from Hyperlend", gasUsed);

        assertEq(IERC20(C.USDC).balanceOf(USER), 7_000e6, "user received the requested USDC");
        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), 3_000e6, PULL_TOLERANCE, "3000 USDC pulled");
        assertApproxEqAbs(IERC20(C.USDC).balanceOf(address(vault)), 0, PULL_TOLERANCE, "idle used up");
        assertLt(gasUsed, 3_000_000, "fits the 3M small block");
    }

    function test_Redeem_PullsUsdcFromHyperlendInSameTransaction() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        _configureEntries(_one(C.USDC), false);

        uint256 shares = vault.balanceOf(USER);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 gasBefore = gasleft();
        vm.prank(USER);
        uint256 assets = vault.redeem((shares * 7) / 10, USER, USER);
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint("redeem gas: redeem pulling USDC from Hyperlend", gasUsed);

        assertApproxEqAbs(assets, 7_000e6, PULL_TOLERANCE, "assets for 70% of the shares");
        assertEq(IERC20(C.USDC).balanceOf(USER), assets, "user received the assets");
        // observed: `redeem` sizes the pull with a 2% slippage allowance (`_includeSlippage`), the surplus stays idle
        assertApproxEqAbs(
            suppliedBefore - _supplied(C.USDC),
            (assets * 102) / 100 - 4_000e6,
            PULL_TOLERANCE,
            "pulled the gap plus the 2% slippage allowance"
        );
        assertLt(gasUsed, 3_000_000, "fits the 3M small block");
    }

    function test_Withdraw_WhenIdleCoversRequest_DoesNotTouchHyperlend() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        _configureEntries(_one(C.USDC), false);
        uint256 suppliedBefore = _supplied(C.USDC);

        vm.prank(USER);
        vault.withdraw(3_000e6, USER, USER);

        assertEq(_supplied(C.USDC), suppliedBefore, "aToken balance untouched");
        assertEq(IERC20(C.USDC).balanceOf(USER), 3_000e6, "user received USDC from idle");
    }

    // ------------------------------------------------------------------ clipping to free liquidity

    function test_InstantWithdraw_ClipsToVirtualUnderlyingBalance() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        _supplySecondSource(2_000e6);
        _configureEntries(_one(C.USDC), true);
        // idle 2000, Hyperlend 6000, second source 2000: a 5000 withdrawal needs 3000 from the markets
        uint256 clip = 1_000e6;
        vm.mockCall(
            C.POOL,
            abi.encodeWithSelector(IHyperlendPool.getVirtualUnderlyingBalance.selector, C.USDC),
            abi.encode(uint128(clip))
        );
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 secondBefore = secondSource.balanceOf(address(vault));

        vm.prank(USER);
        vault.withdraw(5_000e6, USER, USER);

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), clip, PULL_TOLERANCE, "Hyperlend pulled only the clip");
        assertApproxEqAbs(
            secondSource.convertToAssets(secondBefore - secondSource.balanceOf(address(vault))),
            2_000e6,
            PULL_TOLERANCE,
            "second source served the rest"
        );
        assertEq(IERC20(C.USDC).balanceOf(USER), 5_000e6, "user received the requested USDC");
    }

    function test_InstantWithdraw_ClipsToUnderlyingBalanceOfAToken() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        _supplySecondSource(2_000e6);
        _configureEntries(_one(C.USDC), true);
        uint256 clip = 500e6;
        deal(C.USDC, _aToken(C.USDC), clip);
        uint256 suppliedBefore = _supplied(C.USDC);

        // idle 2000, so 2500 come from the markets: 500 (clip) from Hyperlend, 2000 from the second source
        vm.prank(USER);
        vault.withdraw(4_500e6, USER, USER);

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), clip, PULL_TOLERANCE, "Hyperlend pulled only the clip");
        assertEq(IERC20(C.USDC).balanceOf(USER), 4_500e6, "user received the requested USDC");
    }

    // ------------------------------------------------------------------ cap on a flagged asset

    function test_InstantWithdraw_FlaggedUsdc_CapExceeded_SkippedAndServedBySecondSource() public {
        uint256 collateralUsd = _openCapPosition(true);
        _supplySecondSource(_usdcForUsd(collateralUsd));
        _configureEntries(_one(C.USDC), true);

        uint256 pull = _usdcForUsd((collateralUsd * 4) / 10);
        assertTrue(_ltvAboveCapAfterBufferPull(pull), "scenario: pulling 0.4 C of the flagged buffer breaches the cap");
        assertTrue(_collateralFlag(C.USDC), "USDC is flagged");
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 debtBefore = _debt(C.USDC);
        uint256 secondBefore = secondSource.balanceOf(address(vault));
        uint256 idle = IERC20(C.USDC).balanceOf(address(vault));
        uint256 request = idle + pull;

        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantWithdrawalFuseFailed(address(supplyFuse), 0, HyperlendPositionLib.HyperlendLtvCapExceeded.selector);
        uint256 gasBefore = gasleft();
        vm.prank(USER);
        vault.withdraw(request, USER, USER);
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint(
            "redeem gas: cap path, flagged buffer + debt, entry skipped, second source serves",
            gasUsed
        );
        assertLt(gasUsed, 3_000_000, "fits the 3M small block");

        assertEq(_supplied(C.USDC), suppliedBefore, "USDC aToken balance unchanged: effects reverted");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.USDC), "flag unchanged");
        assertApproxEqAbs(
            secondSource.convertToAssets(secondBefore - secondSource.balanceOf(address(vault))),
            pull,
            PULL_TOLERANCE,
            "second source served the redemption"
        );
        assertEq(IERC20(C.USDC).balanceOf(USER), request, "user received the requested USDC");
    }

    function test_InstantWithdraw_FlaggedUsdc_CapExceeded_WithoutSecondSource_Reverts() public {
        uint256 collateralUsd = _openCapPosition(true);
        _configureEntries(_one(C.USDC), false);

        uint256 pull = _usdcForUsd((collateralUsd * 4) / 10);
        assertTrue(_ltvAboveCapAfterBufferPull(pull), "scenario: the pull breaches the cap");
        uint256 request = IERC20(C.USDC).balanceOf(address(vault)) + pull;
        uint256 suppliedBefore = _supplied(C.USDC);

        vm.prank(USER);
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        vault.withdraw(request, USER, USER);

        assertEq(_supplied(C.USDC), suppliedBefore, "nothing pulled");

        // cause check: the identical request succeeds once the MaxLtv word is removed (no cap, nothing to breach)
        bytes32[] memory assetsOnly = new bytes32[](2);
        assetsOnly[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        assetsOnly[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        _grantSubstrates(assetsOnly);
        _configureEntries(_one(C.USDC), false);

        vm.prank(USER);
        vault.withdraw(request, USER, USER);

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), pull, PULL_TOLERANCE, "same request served without cap");
        assertEq(IERC20(C.USDC).balanceOf(USER), request, "user received the requested USDC");
    }

    function test_InstantWithdraw_FlaggedUsdc_UnderCap_Passes() public {
        uint256 collateralUsd = _openCapPosition(true);
        _configureEntries(_one(C.USDC), false);

        uint256 pull = _usdcForUsd((collateralUsd * 2) / 10);
        assertFalse(_ltvAboveCapAfterBufferPull(pull), "scenario: pulling 0.2 C stays under the cap");
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 request = IERC20(C.USDC).balanceOf(address(vault)) + pull;

        uint256 gasBefore = gasleft();
        vm.prank(USER);
        vault.withdraw(request, USER, USER);
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint("redeem gas: cap path, flagged buffer + debt, under cap, Hyperlend pull passes", gasUsed);
        assertLt(gasUsed, 3_000_000, "fits the 3M small block");

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), pull, PULL_TOLERANCE, "pulled from the flagged buffer");
        assertEq(IERC20(C.USDC).balanceOf(USER), request, "user received the requested USDC");
    }

    // ------------------------------------------------------------------ pool revert caught by the fuse

    function test_InstantWithdraw_PoolWithdrawReverts_CaughtExitFailedNoCapCheckServedBySecondSource() public {
        uint256 collateralUsd = _openCapPosition(true);
        _supplySecondSource(_usdcForUsd(collateralUsd));
        _configureEntries(_one(C.USDC), true);
        // malformed MaxLtv word with debt open and a flagged buffer: if the cap check were reached it would revert
        _grantSubstratesWithRawWord(bytes32((uint256(1) << 248) | (uint256(1) << 100) | CAP));

        uint256 pull = _usdcForUsd((collateralUsd * 2) / 10);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 secondBefore = secondSource.balanceOf(address(vault));
        uint256 request = IERC20(C.USDC).balanceOf(address(vault)) + pull;
        assertTrue(_collateralFlag(C.USDC), "USDC is flagged");
        assertGt(_debt(C.USDC), 0, "debt is open");

        vm.mockCallRevert(
            C.POOL,
            abi.encodeWithSelector(IHyperlendPool.withdraw.selector),
            bytes("pool withdraw reverts")
        );

        vm.recordLogs();
        vm.prank(USER);
        vault.withdraw(request, USER, USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(
            _hasLog(logs, address(vault), HyperlendSupplyFuse.HyperlendSupplyFuseExitFailed.selector),
            "HyperlendSupplyFuseExitFailed emitted by the vault"
        );
        (address version, address asset, uint256 failedAmount) = _exitFailedData(logs);
        assertEq(version, address(supplyFuse), "event version");
        assertEq(asset, C.USDC, "event asset");
        assertApproxEqAbs(failedAmount, pull, PULL_TOLERANCE, "event amount is the attempted pull");

        assertFalse(
            _hasLog(logs, address(vault), InstantWithdrawalFuseFailed.selector),
            "no InstantWithdrawalFuseFailed: the pool failure is caught inside the fuse"
        );
        assertEq(_supplied(C.USDC), suppliedBefore, "aToken balance unchanged");
        assertTrue(_collateralFlag(C.USDC), "flag unchanged");
        assertApproxEqAbs(
            secondSource.convertToAssets(secondBefore - secondSource.balanceOf(address(vault))),
            pull,
            PULL_TOLERANCE,
            "second source served the redemption"
        );
        assertEq(IERC20(C.USDC).balanceOf(USER), request, "user received the requested USDC");
    }

    // ------------------------------------------------------------------ K6: unflagged buffer above the cap

    function test_InstantWithdraw_UnflaggedBuffer_WithdrawnAlsoAboveCap() public {
        uint256 collateralUsd = _openCapPosition(false);
        assertFalse(_collateralFlag(C.USDC), "USDC buffer is not collateral");

        // the same pull that breaches the cap when the buffer is flagged (see the skipped-entry test) now passes
        uint256 pull = _usdcForUsd((collateralUsd * 4) / 10);
        assertTrue(
            _ltvAboveCapAfterBufferPull(0),
            "scenario: the position is already above the cap without the buffer"
        );
        _configureEntries(_one(C.USDC), false);
        uint256 suppliedBefore = _supplied(C.USDC);
        uint256 request = IERC20(C.USDC).balanceOf(address(vault)) + pull;

        vm.prank(USER);
        vault.withdraw(request, USER, USER);

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), pull, PULL_TOLERANCE, "buffer pulled above the cap");
        assertEq(IERC20(C.USDC).balanceOf(USER), request, "user received the requested USDC");
        assertFalse(_collateralFlag(C.USDC), "flag stays off");
    }

    // ------------------------------------------------------------------ K7: asset without a grant

    function test_InstantWithdraw_AssetWithoutGrant_SkippedWithUnsupportedAssetSelector() public {
        _depositUsdc(10_000e6);
        _supplyUsdc(6_000e6);
        // entries [WHYPE (grant revoked below), USDC]; the WHYPE entry has no grant at redemption time
        address[] memory assets = new address[](2);
        assets[0] = C.WHYPE;
        assets[1] = C.USDC;
        _configureEntries(assets, false);
        bytes32[] memory onlyUsdc = new bytes32[](1);
        onlyUsdc[0] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        _grantSubstrates(onlyUsdc);
        uint256 suppliedBefore = _supplied(C.USDC);

        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantWithdrawalFuseFailed(
            address(supplyFuse),
            0,
            HyperlendSupplyFuse.HyperlendSupplyFuseUnsupportedAsset.selector
        );
        vm.prank(USER);
        vault.withdraw(7_000e6, USER, USER);

        assertApproxEqAbs(suppliedBefore - _supplied(C.USDC), 3_000e6, PULL_TOLERANCE, "USDC entry served the pull");
        assertEq(IERC20(C.USDC).balanceOf(USER), 7_000e6, "user received the requested USDC");
    }

    // ------------------------------------------------------------------ helpers

    /// @notice Alpha supplies `amount_` of the vault's idle USDC to Hyperlend
    function _supplyUsdc(uint256 amount_) internal {
        _execute(_supplyAction(C.USDC, amount_));
    }

    /// @notice Alpha deposits `amount_` of the vault's idle USDC into the second source
    function _supplySecondSource(uint256 amount_) internal {
        _execute(
            FuseAction(
                address(erc4626SupplyFuse),
                abi.encodeCall(
                    Erc4626SupplyFuse.enter,
                    (
                        Erc4626SupplyFuseEnterData({
                            vault: address(secondSource),
                            vaultAssetAmount: amount_,
                            minSharesOut: 0
                        })
                    )
                )
            )
        );
    }

    /// @notice Writes the instant-withdraw list: one Hyperlend entry per asset, then (optionally) the second source
    function _configureEntries(address[] memory hyperlendAssets_, bool withSecondSource_) internal {
        uint256 n = hyperlendAssets_.length + (withSecondSource_ ? 1 : 0);
        InstantWithdrawalFusesParamsStruct[] memory cfg = new InstantWithdrawalFusesParamsStruct[](n);
        for (uint256 i; i < hyperlendAssets_.length; ++i) {
            bytes32[] memory params = new bytes32[](2);
            params[1] = bytes32(uint256(uint160(hyperlendAssets_[i])));
            cfg[i] = InstantWithdrawalFusesParamsStruct({fuse: address(supplyFuse), params: params});
        }
        if (withSecondSource_) {
            bytes32[] memory params2 = new bytes32[](2);
            params2[1] = bytes32(uint256(uint160(address(secondSource))));
            cfg[n - 1] = InstantWithdrawalFusesParamsStruct({fuse: address(erc4626SupplyFuse), params: params2});
        }
        vm.prank(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vault)).configureInstantWithdrawalFuses(cfg);
    }

    /// @notice USER deposit, WHYPE collateral C (dealt), USDC buffer of 0.6 C (flagged or not), USDC debt of 0.4 C, MaxLtv 0.3.
    ///         Returns C in WAD USD.
    function _openCapPosition(bool flagged_) internal returns (uint256 collateralUsd_) {
        collateralUsd_ = _usdValue(C.WHYPE, WHYPE_COLLATERAL);
        _depositUsdc(_usdcForUsd(collateralUsd_ * 2));
        _supplyUsdc(_usdcForUsd((collateralUsd_ * 6) / 10));
        if (!flagged_) {
            // switched off while there is no debt yet (with the debt the cap would reject it)
            _execute(_disableCollateralAction(C.USDC));
        }
        _dealToVault(C.WHYPE, WHYPE_COLLATERAL);
        _execute(_supplyAction(C.WHYPE, WHYPE_COLLATERAL));
        _execute(_borrowAction(C.USDC, _usdcForUsd((collateralUsd_ * 4) / 10)));
        _grantSubstratesWithMaxLtv(CAP);
        assertEq(_collateralFlag(C.USDC), flagged_, "buffer flag as requested");
    }

    /// @notice True when debt / collateral exceeds the cap after `pull_` USDC leave the buffer (flag respected)
    function _ltvAboveCapAfterBufferPull(uint256 pull_) internal view returns (bool) {
        uint256 collateralUsd = _usdValue(C.WHYPE, _supplied(C.WHYPE));
        if (_collateralFlag(C.USDC)) {
            collateralUsd += _usdValue(C.USDC, _supplied(C.USDC) - pull_);
        }
        return _usdValue(C.USDC, _debt(C.USDC)) * WAD > CAP * collateralUsd;
    }

    /// @notice Decodes the first `HyperlendSupplyFuseExitFailed` log emitted by the vault
    function _exitFailedData(
        Vm.Log[] memory logs_
    ) internal view returns (address version_, address asset_, uint256 amount_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(vault) &&
                logs_[i].topics.length > 0 &&
                logs_[i].topics[0] == HyperlendSupplyFuse.HyperlendSupplyFuseExitFailed.selector
            ) {
                return abi.decode(logs_[i].data, (address, address, uint256));
            }
        }
        revert("ExitFailed log not found");
    }

    function _usdcForUsd(uint256 usd_) internal view returns (uint256) {
        return _amountForUsd(C.USDC, usd_);
    }
}
