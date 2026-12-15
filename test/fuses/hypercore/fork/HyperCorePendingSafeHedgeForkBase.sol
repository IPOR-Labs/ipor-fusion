// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSendAssetData
} from "../../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {
    HyperCoreCancelFuse,
    HyperCoreCancelFuseCancelByOidData
} from "../../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {IporFusionMarkets} from "../../../../contracts/libraries/IporFusionMarkets.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {HyperCoreHyperlendHedgeForkBase} from "./HyperCoreHyperlendHedgeForkBase.sol";

/// @title HyperCorePendingSafeHedgeForkBase
/// @notice IL-9778 fork base: the hedged strategy vault of IL-9777 (long on the real Hyperlend pool, market 63; short on
///         mocked HyperCore, market 55) wired with the pending-safe hook on `execute` and `updateMarketsBalances`, the
///         entry contract `HyperCorePendingSafeExecutor` (granted `ALPHA_ROLE`), `HyperCoreSendFuse` (with a self-send
///         substrate set) to open a pending window, and `HyperCoreCancelFuse`.
/// @dev Inherits `HyperCoreHyperlendHedgeForkBase` without changing it. Concrete suites return their own fork block
///      offset from `_forkBlock()` (hedge tests 40, bridge-window tests 41..44). The window is opened by a real `HyperCoreSendFuse` self-send
///      (spot -> native perp, `EFFECT_NONE`); the window length is the default 2 s and the suites never warp, so the
///      window stays open for the whole test. `_openPendingWindow` returns nothing; `pendingUntil` holds the expected
///      `HyperCoreActionPending` argument. Reusable by the bridge-window tests: `executor`, `pendingSafeHook`, `sendFuse`, `cancelFuse`,
///      `_openPendingWindow`, `_viaExecutor`, `_viaExecutorExpectRevert`, `_directExpectPending`, the action builders
///      `_cancelAction` and `_sendSelfAction`, and the position readers `_position` / `Position`.
abstract contract HyperCorePendingSafeHedgeForkBase is HyperCoreHyperlendHedgeForkBase {
    /// @dev USDC (Core wei, 8 decimals) held on Core spot before the window and moved to perp by the opening send
    uint64 internal constant CORE_SPOT_USDC_WEI = 100e8;
    /// @dev USDC (6 decimals) of the vault wallet that the spot balance above stands for (keeps the vault value flat)
    uint256 internal constant CORE_SPOT_USDC = 100e6;
    /// @dev Amount of the opening self-send (Core wei)
    uint64 internal constant WINDOW_SEND_WEI = 10e8;

    HyperCorePendingSafeExecutor internal executor;
    HyperCorePendingSafeActionPreHook internal pendingSafeHook;
    HyperCoreSendFuse internal sendFuse;
    HyperCoreCancelFuse internal cancelFuse;

    /// @dev `pendingUntil` of the record created by the last `_openPendingWindow`
    uint64 internal pendingUntil;

    /// @dev Hyperlend position of the vault: variable USDC debt, USDC and WHYPE aTokens, USDC wallet balance
    struct Position {
        uint256 usdcDebt;
        uint256 usdcSupplied;
        uint256 whypeSupplied;
        uint256 usdcWallet;
    }

    function setUp() public virtual override {
        super.setUp();
        _deployPendingSafe();
    }

    /// @dev Deploys the entry contract and the pending-safe hook, grants `ALPHA_ROLE` (no delay) to the entry contract,
    ///      replaces the hook of `execute` and `updateMarketsBalances`, and adds the send and cancel fuses.
    function _deployPendingSafe() internal {
        HyperCoreTestHelper.etchCoreWriter(vm);

        executor = new HyperCorePendingSafeExecutor();
        pendingSafeHook = new HyperCorePendingSafeActionPreHook(address(executor));

        vm.prank(ATOMIST);
        IporFusionAccessManager(accessManager).grantRole(Roles.ALPHA_ROLE, address(executor), 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(pendingSafeHook);
        implementations[1] = address(pendingSafeHook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(PRE_HOOKS_MANAGER);
        PlasmaVaultGovernance(address(vault)).setPreHookImplementations(selectors, implementations, substrates);

        sendFuse = new HyperCoreSendFuse(CORE_MARKET_ID);
        cancelFuse = new HyperCoreCancelFuse(CORE_MARKET_ID);
        address[] memory fuses = new address[](2);
        fuses[0] = address(sendFuse);
        fuses[1] = address(cancelFuse);

        // the base grant is replaced as a whole: the four substrates of the base plus the self-send destination and cap
        bytes32[] memory coreSubstrates = new bytes32[](6);
        coreSubstrates[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, C.USDC);
        coreSubstrates[1] = HyperCoreSubstrateLib.encodePerpMarket(PERP_INDEX, 1_000_000e6, false);
        coreSubstrates[2] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxMarkOracleDeviationBps,
            uint240(CORE_MARK_ORACLE_BAND_BPS)
        );
        coreSubstrates[3] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        coreSubstrates[4] = HyperCoreSubstrateLib.encodeDestination(address(vault));
        coreSubstrates[5] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, 1_000_000e8);

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.grantMarketSubstrates(CORE_MARKET_ID, coreSubstrates);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ window

    /// @notice Opens a pending HyperCore transfer window with a real `HyperCoreSendFuse` self-send (spot -> native
    ///         perp). The Core spot balance is created from vault wallet USDC so that the vault value stays flat: the
    ///         cached value of market 55 is the live value at the send. Records `pendingUntil` (send time + 2 s). The
    ///         suites never warp, so the window stays open.
    function _openPendingWindow() internal {
        core.setSpotBalance(
            address(vault),
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: CORE_SPOT_USDC_WEI, hold: 0, entryNtl: 0})
        );
        _setUsdcBalance(_usdcBalance() - CORE_SPOT_USDC);

        _execute(_sendSelfAction(WINDOW_SEND_WEI));
        pendingUntil = uint64(block.timestamp + 2);
    }

    /// @notice Self-send of `amountWei_` USDC from Core spot to the native perp account
    function _sendSelfAction(uint64 amountWei_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(sendFuse),
                abi.encodeCall(
                    HyperCoreSendFuse.enterSendAsset,
                    (
                        HyperCoreSendFuseSendAssetData({
                            destination: address(vault),
                            sourceDex: HyperCoreLib.SPOT_DEX,
                            destinationDex: HyperCoreLib.NATIVE_PERP_DEX,
                            tokenIndex: HyperCoreLib.USDC_TOKEN,
                            amountWei: amountWei_
                        })
                    )
                )
            );
    }

    /// @notice Cancel of a resting order of the hedge perp by order id
    function _cancelAction(uint64 oid_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(cancelFuse),
                abi.encodeCall(
                    HyperCoreCancelFuse.enterCancelByOid,
                    (HyperCoreCancelFuseCancelByOidData({asset: PERP_INDEX, oid: oid_}))
                )
            );
    }

    // ------------------------------------------------------------------ execution through the entry contract

    /// @notice Executes `actions_` through the entry contract as the alpha
    function _viaExecutor(FuseAction[] memory actions_) internal {
        vm.prank(ALPHA);
        executor.execute(address(vault), actions_);
    }

    /// @notice Single-action variant of `_viaExecutor`
    function _viaExecutor(FuseAction memory action_) internal {
        _viaExecutor(_arr(action_));
    }

    /// @notice Expects the entry contract to reject the batch with `HyperCorePendingSafeExecutorActionNotAllowed(index,
    ///         fuse, selector)` (full data), the selector taken from the action data at `index_`
    function _viaExecutorExpectRevert(FuseAction[] memory actions_, uint256 index_) internal {
        FuseAction memory rejected = actions_[index_];
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                index_,
                rejected.fuse,
                bytes4(rejected.data)
            )
        );
        vm.prank(ALPHA);
        executor.execute(address(vault), actions_);
    }

    /// @notice Expects a direct `vault.execute` by the alpha to revert with `HyperCoreActionPending(pendingUntil)`
    function _directExpectPending(FuseAction[] memory actions_) internal {
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(ALPHA);
        vault.execute(actions_);
    }

    function _arr(FuseAction memory action_) internal pure returns (FuseAction[] memory a_) {
        a_ = new FuseAction[](1);
        a_[0] = action_;
    }

    // ------------------------------------------------------------------ position

    function _position() internal view returns (Position memory p_) {
        p_ = Position({
            usdcDebt: _debt(C.USDC),
            usdcSupplied: _supplied(C.USDC),
            whypeSupplied: _supplied(C.WHYPE),
            usdcWallet: _usdcBalance()
        });
    }

    /// @notice Creates a USDC buffer of `amount_` from the vault wallet; with `flagOff_` in one `execute` as the
    ///         README recipe (supply, then `HyperlendCollateralFuse.exit`), so the buffer does not count as collateral.
    ///         Must run before the window (the disable is not allowed through the entry contract).
    function _createUsdcBuffer(uint256 amount_, bool flagOff_) internal {
        FuseAction[] memory actions = new FuseAction[](flagOff_ ? 2 : 1);
        actions[0] = _supplyAction(C.USDC, amount_);
        if (flagOff_) {
            actions[1] = _disableCollateralAction(C.USDC);
        }
        _execute(actions);
    }

    /// @dev The hedge market id used for the swapper fuse of the forbidden-list test
    function _swapperMarketId() internal pure returns (uint256) {
        return IporFusionMarkets.UNIVERSAL_TOKEN_SWAPPER;
    }
}
