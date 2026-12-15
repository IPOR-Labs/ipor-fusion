// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreSpotOrderFuse,
    HyperCoreSpotOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {HyperCorePerpMarkPriceFeed} from "../../../contracts/price_oracle/price_feed/HyperCorePerpMarkPriceFeed.sol";
import {MockERC20} from "../../test_helpers/MockERC20.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @title HyperCoreSpotFlowTestBase
/// @notice IL-9771: simulator flow base for the HyperCore spot order fuse (market 55, HYPE/USDC pair 107).
///         Builds on `HyperCoreEffectSettlementBase` (factory vault, full market 55 configuration, 1,000,000 USDC
///         deposited by `_user`) and adds, in `setUp`:
///         - `HyperCoreSpotOrderFuse` (`_spotFuse`) and a 18-decimal mock WHYPE (`_whype`);
///         - the real `HyperCorePerpMarkPriceFeed(150, 2, USDC)` registered as the price source of WHYPE in
///           `_priceManager`, so the HYPE balance is valued at the perp mark;
///         - the base substrate list copy plus `SpotToken(150, WHYPE)`, `SpotMarket(107, ...)`,
///           `SpotBalanceCap(150, ...)`;
///         - the hooks of PR #86: `HyperCorePendingSafeActionPreHook` (entry contract `_entry`, ALPHA role) on
///           `execute` and `updateMarketsBalances`; the six share-priced flows keep the capital flow hook of the base;
///         - simulator prices: perp mark and oracle 40 USDC, spot price of pair 107 40.02 USDC (+5 bps), spot fee 7 bps.
/// @dev Surface for later tasks: constants below; `_spotOrder` (FuseAction), `_coreDeposit`, `_buy`/`_sell`
///      (place an order and run the simulator block), `_settleWindow` (pass the window and refresh),
///      `_hypeWei`/`_usdcWei` (Core balances), `_marketValueUsd6` (stored market 55 value in vault underlying units)
///      and `_expectedValueUsd6` (value computed from simulator balances and the mark, no valuation code).
///      The price math helpers (`_spotFillUsdcWei`, `_buyNetHypeWei`, `_sellNetUsdcWei`) restate the simulator rules.
abstract contract HyperCoreSpotFlowTestBase is HyperCoreEffectSettlementBase {
    uint32 internal constant SPOT_MARKET = 107;
    uint64 internal constant HYPE_TOKEN = 150;
    /// @dev HYPE perp mark and oracle price, raw (szDecimals 2: raw / 1e4 USDC) = 40 USDC.
    uint64 internal constant MARK_PX_RAW = 400_000;
    uint256 internal constant MARK_USD = 40;
    /// @dev Simulator spot price of pair 107, raw (unit 1e-6 USDC): 40.02 USDC, 5 bps above the mark.
    uint64 internal constant SPOT_PX_RAW = 40_020_000;
    /// @dev Simulator spot fee in 1e-6 (7 bps).
    uint16 internal constant SPOT_FEE = 700;
    uint256 internal constant FEE_DENOMINATOR = 1e6;
    uint16 internal constant BAND_BPS = 100;
    uint32 internal constant SPOT_WINDOW = 2;
    uint88 internal constant MAX_NOTIONAL_USD6 = 10_000e6;
    uint128 internal constant BALANCE_CAP_USD6 = 10_000e6;
    /// @dev HYPE lot in the 1e8 order scale (szDecimals 2).
    uint64 internal constant HYPE_LOT = 1e6;

    HyperCoreSpotOrderFuse internal _spotFuse;
    MockERC20 internal _whype;
    HyperCorePerpMarkPriceFeed internal _markFeed;
    HyperCorePendingSafeExecutor internal _entry;
    HyperCorePendingSafeActionPreHook internal _hook;

    uint128 internal _nextCloid = 100;

    function setUp() public virtual override {
        super.setUp();

        _whype = new MockERC20("Wrapped HYPE", "WHYPE", 18);
        _spotFuse = new HyperCoreSpotOrderFuse(MARKET_ID);
        address[] memory fuses = new address[](1);
        fuses[0] = address(_spotFuse);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);

        _markFeed = new HyperCorePerpMarkPriceFeed(HYPE_PERP, 2, address(_usdc));
        address[] memory assets = new address[](1);
        assets[0] = address(_whype);
        address[] memory sources = new address[](1);
        sources[0] = address(_markFeed);
        vm.prank(_atomist);
        _priceManager.setAssetsPriceSources(assets, sources);

        _grantSpotSubstrates();
        _installSpotHooks();

        CoreSimulatorLib.setMarkPx(HYPE_PERP, MARK_PX_RAW);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, MARK_PX_RAW);
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, SPOT_PX_RAW);
        CoreSimulatorLib.setSpotMakerFee(SPOT_FEE);
    }

    // ------------------------------------------------------------------
    // fixture
    // ------------------------------------------------------------------

    /// @dev Own copy of the base substrate list (`_grantBaseSubstrates` is private) plus the three spot grants.
    function _grantSpotSubstrates() internal {
        bytes32[] memory substrates = new bytes32[](12);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(_usdc));
        substrates[1] = HyperCoreSubstrateLib.encodePerpMarket(HYPE_PERP, 1_000_000e6, false);
        substrates[2] = HyperCoreSubstrateLib.encodeDestination(HyperCoreLib.systemAddress(USDC_TOKEN));
        substrates[3] = HyperCoreSubstrateLib.encodeDestination(address(_vault));
        substrates[4] = HyperCoreSubstrateLib.encodeBuilder(_builder, 100);
        substrates[5] = HyperCoreSubstrateLib.encodeSendCap(USDC_TOKEN, type(uint128).max);
        substrates[6] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 2);
        substrates[7] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6,
            1_000_000e6
        );
        substrates[8] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        substrates[9] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, address(_whype));
        substrates[10] = HyperCoreSpotSubstrateLib.encodeSpotMarket(
            SPOT_MARKET,
            MAX_NOTIONAL_USD6,
            BAND_BPS,
            SPOT_WINDOW
        );
        substrates[11] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, BALANCE_CAP_USD6);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, substrates);
    }

    /// @dev Pattern of `HyperCorePendingSafeReductionFlowTest._rewireExecuteHooks`: the pending-safe hook replaces the
    ///      pending hook of the base on `execute` and `updateMarketsBalances`; the capital flow hook stays on the six
    ///      share-priced flows (the spot fuse wiring gate needs them).
    function _installSpotHooks() internal {
        _entry = new HyperCorePendingSafeExecutor();
        _hook = new HyperCorePendingSafeActionPreHook(address(_entry));
        vm.prank(_atomist);
        _accessManager.grantRole(Roles.ALPHA_ROLE, address(_entry), 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(_hook);
        implementations[1] = address(_hook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    // ------------------------------------------------------------------
    // actions
    // ------------------------------------------------------------------

    function _spotOrder(
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        uint128 cloid_
    ) internal view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(_spotFuse),
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.enter.selector,
                HyperCoreSpotOrderFuseEnterData({
                    spotIndex: SPOT_MARKET,
                    isBuy: isBuy_,
                    limitPx: limitPx_,
                    sz: sz_,
                    cloid: cloid_
                })
            )
        );
    }

    /// @dev Moves `usdc6_` of the vault's USDC to Core spot, runs the simulator block and settles the record.
    function _coreDeposit(uint256 usdc6_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(_depositFuse),
            abi.encodeWithSelector(
                HyperCoreDepositFuse.enter.selector,
                HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: usdc6_})
            )
        );
        _vault.execute(actions);
        _settleWindow();
    }

    /// @dev Sends a spot order and runs the simulator block, leaving the pending record open (window not passed).
    function _sendSpotOrder(bool isBuy_, uint64 limitPx_, uint64 sz_) internal {
        _vault.execute(_spotOrder(isBuy_, limitPx_, sz_, _nextCloid++));
        CoreSimulatorLib.nextBlock();
    }

    /// @dev Passes the window and a Core block, then refreshes market 55 so the record settles.
    function _settleWindow() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record settled");
    }

    /// @dev End of the open record's window (the `HyperCoreActionPending` revert data), read from the vault storage.
    function _pendingUntil() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
    }

    // ------------------------------------------------------------------
    // reads and expected values (independent of the valuation code)
    // ------------------------------------------------------------------

    function _hypeWei() internal view returns (uint256) {
        return HyperCoreLib.spotBalance(address(_vault), HYPE_TOKEN).total;
    }

    function _usdcWei() internal view returns (uint256) {
        return HyperCoreLib.spotBalance(address(_vault), USDC_TOKEN).total;
    }

    /// @dev Stored market 55 value in vault underlying units (USDC, 6 decimals).
    function _marketValueUsd6() internal view returns (uint256) {
        return _vault.totalAssetsInMarket(MARKET_ID);
    }

    /// @dev Value of the Core spot balances: USDC wei (8 decimals) plus HYPE wei (8 decimals) at the mark, floored to
    ///      USDC with 6 decimals. Both legs have 8 Core decimals: value6 = (usdcWei + hypeWei * mark) / 100.
    function _expectedValueUsd6() internal view returns (uint256) {
        return (_usdcWei() + _hypeWei() * MARK_USD) / 100;
    }

    /// @dev USDC wei (8 decimals) moved by a fill of `sz_` (1e8 scale) at the simulator spot price: sz * spot / 1e8,
    ///      where the spot price in the 1e8 scale is the raw price times 10^szDecimals (100).
    function _spotFillUsdcWei(uint64 sz_) internal pure returns (uint256) {
        return (uint256(sz_) * uint256(SPOT_PX_RAW) * 100) / 1e8;
    }

    /// @dev HYPE wei credited by a buy of `sz_`: the size minus the fee, taken in HYPE (weiDecimals 8 = order scale).
    function _buyNetHypeWei(uint64 sz_) internal pure returns (uint256) {
        return uint256(sz_) - (uint256(sz_) * SPOT_FEE) / FEE_DENOMINATOR;
    }

    /// @dev USDC wei credited by a sell of `sz_`: the proceeds minus the fee, taken in USDC.
    function _sellNetUsdcWei(uint64 sz_) internal pure returns (uint256) {
        uint256 proceeds = _spotFillUsdcWei(sz_);
        return proceeds - (proceeds * SPOT_FEE) / FEE_DENOMINATOR;
    }
}
