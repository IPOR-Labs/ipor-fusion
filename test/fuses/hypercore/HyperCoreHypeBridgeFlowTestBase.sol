// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreSpotOrderFuse,
    HyperCoreSpotOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {
    HyperCoreHypeBridgeFuse,
    HyperCoreHypeBridgeFuseEnterData,
    HyperCoreHypeBridgeFuseExitData
} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCoreHypeBridgeCreateFuse} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeCreateFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreCapitalFlowGatesLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatesLib.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {HyperCorePerpMarkPriceFeed} from "../../../contracts/price_oracle/price_feed/HyperCorePerpMarkPriceFeed.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @notice WHYPE for the simulator flows: the behaviour of the canonical wrapped native token (18 decimals, `deposit`
///         and `receive` mint 1:1, `withdraw` burns and pays with `transfer`, i.e. the fixed 2300 gas stipend) with the
///         standard ERC20 `Transfer` event. The simulator scans the logs of every block for ERC20 transfers to system
///         addresses and reads the sender and the receiver from the indexed topics, so a token whose `Transfer` has no
///         indexed parameters cannot be used in a flow that calls `CoreSimulatorLib.nextBlock()`.
contract HyperCoreHypeBridgeFlowWhype is ERC20 {
    constructor() ERC20("Wrapped HYPE", "WHYPE") {}

    receive() external payable {
        deposit();
    }

    function deposit() public payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 wad_) external {
        _burn(msg.sender, wad_);
        // `transfer` forwards exactly 2300 gas to the recipient, like the canonical contract
        payable(msg.sender).transfer(wad_);
    }
}

/// @title HyperCoreHypeBridgeFlowTestBase
/// @notice Simulator flow base for the HYPE bridge fuses (market 55, WHYPE as the EVM side of HYPE token 150).
///         Builds on `HyperCoreEffectSettlementBase` (factory vault, full market 55 configuration, 1,000,000 USDC
///         deposited by `_user`) and adds, in `setUp`:
///         - the real `HyperCoreHypeBridgeFuse` (`_bridgeFuse`) and `HyperCoreHypeBridgeCreateFuse` (`_createFuse`),
///           both added to the vault, plus `HyperCoreSpotOrderFuse` (`_spotFuse`) to buy and sell HYPE on Core;
///         - `HyperCoreHypeBridgeFlowWhype` (`_whype`) as WHYPE, priced by the real `HyperCorePerpMarkPriceFeed(150, 2, USDC)`;
///         - the market 55 grants copied from the spot flow base plus `SendCap(150)`, WHYPE granted in market 7 and
///           the dependency 55 -> 7, so the balance of WHYPE on the vault is priced next to the Core balance;
///         - the hooks: capital flow hook on the six share-priced flows, pending-safe hook (entry contract `_entry`)
///           on `execute` and `updateMarketsBalances`;
///         - the adapter, created by `execute` of `HyperCoreHypeBridgeCreateFuse.enter()`, with its HyperCore account
///           activated and a reserve of `ADAPTER_RESERVE_WEI` HYPE on Core (pays bridge-out fees and keeps the
///           account alive; it never belongs to the vault).
///         - simulator prices: perp mark and oracle 40 USDC, spot price of pair 107 40.02 USDC, spot fee 7 bps.
/// @dev Surface for later suites:
///      - actions: `_enterBridge` (EVM -> Core, WHYPE wei), `_exitBridge` (Core -> EVM, HyperCore wei),
///        `_finalizeAdapter` (the operator call; the test contract holds the ALPHA role), `_spotOrder`, `_buy`,
///        `_sell`, `_coreDeposit`, `_seedWhype`, `_giveCoreHype`, `_userDeposit`;
///      - time: `_settleWindow` (pass the window and a Core block, refresh, assert the record settled),
///        `_refreshAndTotalAssets` and `_refreshMarkets` (refresh without the settle assertion);
///      - reads: `_adapter`, `_adapterPhase`, `_hypeWei`, `_usdcWei`, `_adapterCoreWei`, `_adapterNativeWei`,
///        `_adapterWhypeWei`, `_vaultWhypeWei`, `_pendingUntil`;
///      - the delivered counter the bridge fuse records against: `_deliveredWei` (the adapter view
///        `balanceOf(vault)`), `_deliveredStored` (the storage slot, no view logic), `_expectRefreshSettles` and
///        `_passWindow` (time only, no refresh) to prove a record closes after the delivery and not before;
///      - rescue (owner of the vault, `_owner`): `_rescueState`, `_requestRescue`, `_cancelRescue`, `_rescueToVault`,
///        `_rescueCoreToVault`, `_warpRescueDelay`;
///      - reported value: `_stored55`, `_stored7`, `_reportedUsd6` (the stored values of the two markets, no refresh);
///      - independent expectations (balances and the mark only, no valuation code): `_coreUsd6`, `_evmUsd6`,
///        `_expectedReportedUsd6` (reads the live simulator and token balances) and the order price math;
///      - separate economic ledger: `_ledgerCoreWei` counts the HYPE of the vault, the adapter and the value in
///        flight, in HyperCore wei, and never uses a reported value;
///      - `_setDependency(false)` removes the dependency 55 -> 7 (the vault then misprices the HYPE in transit).
abstract contract HyperCoreHypeBridgeFlowTestBase is HyperCoreEffectSettlementBase {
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
    uint128 internal constant SEND_CAP_WEI = 1_000e8;
    /// @dev HYPE lot in the 1e8 order scale (szDecimals 2).
    uint64 internal constant HYPE_LOT = 1e6;
    /// @dev One HyperCore unit of HYPE is 1e10 wei of WHYPE.
    uint256 internal constant WEI_PER_CORE_UNIT = 1e10;
    /// @dev HYPE reserve of the adapter's HyperCore account, in HyperCore wei (1 HYPE).
    uint64 internal constant ADAPTER_RESERVE_WEI = 1e8;
    /// @dev USDC kept on the adapter's HyperCore account (8 decimals, 10 USDC).
    uint64 internal constant ADAPTER_USDC_WEI = 10e8;
    address internal constant CORE_WRITER_ADDRESS = 0x3333333333333333333333333333333333333333;
    /// @dev Storage slot of the adapter's delivered counter (slots 0-2 transfer, 3 sweep flag, 4 rescue state).
    uint256 internal constant DELIVERED_SLOT = 5;

    HyperCoreSpotOrderFuse internal _spotFuse;
    HyperCoreHypeBridgeFuse internal _bridgeFuse;
    HyperCoreHypeBridgeCreateFuse internal _createFuse;
    HyperCoreHypeBridgeFlowWhype internal _whype;
    HyperCorePerpMarkPriceFeed internal _markFeed;
    HyperCorePendingSafeExecutor internal _entry;
    HyperCorePendingSafeActionPreHook internal _hook;

    uint128 internal _nextCloid = 100;

    function setUp() public virtual override {
        super.setUp();

        _whype = new HyperCoreHypeBridgeFlowWhype();
        _spotFuse = new HyperCoreSpotOrderFuse(MARKET_ID);
        _bridgeFuse = new HyperCoreHypeBridgeFuse(MARKET_ID, address(_whype), HYPE_TOKEN);
        _createFuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, address(_whype), HYPE_TOKEN);
        address[] memory fuses = new address[](3);
        fuses[0] = address(_spotFuse);
        fuses[1] = address(_bridgeFuse);
        fuses[2] = address(_createFuse);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);

        _markFeed = new HyperCorePerpMarkPriceFeed(HYPE_PERP, 2, address(_usdc));
        address[] memory assets = new address[](1);
        assets[0] = address(_whype);
        address[] memory sources = new address[](1);
        sources[0] = address(_markFeed);
        vm.prank(_atomist);
        _priceManager.setAssetsPriceSources(assets, sources);

        _grantBridgeSubstrates();
        _installBridgeHooks();

        CoreSimulatorLib.setMarkPx(HYPE_PERP, MARK_PX_RAW);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, MARK_PX_RAW);
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, SPOT_PX_RAW);
        CoreSimulatorLib.setSpotMakerFee(SPOT_FEE);

        _createAdapter();
    }

    // ------------------------------------------------------------------
    // fixture
    // ------------------------------------------------------------------

    /// @dev Own copy of the base substrate list (`_grantBaseSubstrates` of the parent is private) plus the HYPE
    ///      grants (spot token, spot market, balance cap, send cap), WHYPE in market 7 and the dependency 55 -> 7.
    function _grantBridgeSubstrates() internal {
        bytes32[] memory substrates = new bytes32[](13);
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
        substrates[12] = HyperCoreSubstrateLib.encodeSendCap(HYPE_TOKEN, SEND_CAP_WEI);

        bytes32[] memory marketSevenSubstrates = new bytes32[](1);
        marketSevenSubstrates[0] = bytes32(uint256(uint160(address(_whype))));

        vm.startPrank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, substrates);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(UNDERLYING_MARKET_ID, marketSevenSubstrates);
        vm.stopPrank();

        _setDependency(true);
    }

    /// @dev Installs or removes the dependency 55 -> 7. Without it a refresh of market 55 leaves the WHYPE balance of
    ///      the vault priced at an older value (the pinned mispricing of the bridge).
    function _setDependency(bool installed_) internal {
        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        uint256[][] memory dependencies = new uint256[][](1);
        if (installed_) {
            dependencies[0] = new uint256[](1);
            dependencies[0][0] = UNDERLYING_MARKET_ID;
        } else {
            dependencies[0] = new uint256[](0);
        }
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).updateDependencyBalanceGraphs(markets, dependencies);
    }

    /// @dev Pattern of the spot flow base: the pending-safe hook replaces the pending hook of the parent on `execute`
    ///      and `updateMarketsBalances`; the capital flow hook stays on the six share-priced flows (the bridge fuse
    ///      wiring gate needs them).
    function _installBridgeHooks() internal {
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

    /// @dev Creates the adapter through the creation fuse (parameterless `enter()` through `execute`), activates its
    ///      HyperCore account and funds the reserve. The operator of the adapter is this contract (ALPHA role).
    function _createAdapter() internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(_createFuse),
            abi.encodeWithSelector(HyperCoreHypeBridgeCreateFuse.enter.selector)
        );
        _vault.execute(actions);

        address adapter = _adapter();
        assertTrue(adapter != address(0), "the creation fuse stored an adapter");
        CoreSimulatorLib.forceAccountActivation(adapter);
        CoreSimulatorLib.forceSpotBalance(adapter, USDC_TOKEN, ADAPTER_USDC_WEI);
        CoreSimulatorLib.forceSpotBalance(adapter, HYPE_TOKEN, ADAPTER_RESERVE_WEI);
    }

    // ------------------------------------------------------------------
    // actions
    // ------------------------------------------------------------------

    function _bridgeAction(bytes memory data_) internal view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(address(_bridgeFuse), data_);
    }

    /// @dev EVM -> Core: `execute` of `HyperCoreHypeBridgeFuse.enter` with `amountEvm_` wei of WHYPE.
    function _enterBridge(uint256 amountEvm_) internal {
        _vault.execute(
            _bridgeAction(
                abi.encodeWithSelector(
                    HyperCoreHypeBridgeFuse.enter.selector,
                    HyperCoreHypeBridgeFuseEnterData({amount: amountEvm_})
                )
            )
        );
    }

    /// @dev Core -> EVM: `execute` of `HyperCoreHypeBridgeFuse.exit` with `amountCore_` HyperCore units of HYPE.
    function _exitBridge(uint64 amountCore_) internal {
        _vault.execute(
            _bridgeAction(
                abi.encodeWithSelector(
                    HyperCoreHypeBridgeFuse.exit.selector,
                    HyperCoreHypeBridgeFuseExitData({amountWei: amountCore_})
                )
            )
        );
    }

    /// @dev The operator call: `finalize()` of the adapter, as the ALPHA role holder.
    function _finalizeAdapter() internal returns (IHyperCoreHypeBridgeAdapter.Step) {
        return IHyperCoreHypeBridgeAdapter(_adapter()).finalize();
    }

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

    /// @dev Sends a spot order, runs the simulator block and settles the record.
    function _tradeAndSettle(bool isBuy_, uint64 limitPx_, uint64 sz_) internal {
        _vault.execute(_spotOrder(isBuy_, limitPx_, sz_, _nextCloid++));
        CoreSimulatorLib.nextBlock();
        _settleWindow();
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

    /// @dev Puts `amountEvm_` wei of WHYPE on the vault (wrapped native HYPE, so the token stays fully backed).
    function _seedWhype(uint256 amountEvm_) internal {
        vm.deal(address(this), address(this).balance + amountEvm_);
        _whype.deposit{value: amountEvm_}();
        _whype.transfer(address(_vault), amountEvm_);
    }

    /// @dev Activates the vault's HyperCore account, sets its HYPE balance and caches both markets (no USDC on Core).
    function _giveCoreHype(uint64 hypeWei_) internal {
        CoreSimulatorLib.forceAccountActivation(address(_vault));
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, hypeWei_);
        _refreshMarkets();
    }

    /// @dev Passes the window and a Core block, then refreshes market 55 (and 7 through the dependency) so the
    ///      record settles.
    function _settleWindow() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record settled");
    }

    /// @dev Refreshes both markets explicitly (the only way to refresh market 7 without the dependency).
    function _refreshMarkets() internal {
        uint256[] memory marketIds = new uint256[](2);
        marketIds[0] = MARKET_ID;
        marketIds[1] = UNDERLYING_MARKET_ID;
        vm.prank(_atomist);
        _vault.updateMarketsBalances(marketIds);
    }

    /// @dev Deposit of `assets6_` USDC by the whitelisted user; returns the minted shares.
    function _userDeposit(uint256 assets6_) internal returns (uint256 shares) {
        _usdc.mint(_user, assets6_);
        vm.startPrank(_user);
        _usdc.approve(address(_vault), assets6_);
        shares = _vault.deposit(assets6_, _user);
        vm.stopPrank();
    }

    /// @dev A deposit of `_user` is refused by the transit gate: the amount of the open transfer is at the adapter.
    function _expectUserDepositRefusedInTransit(uint256 assets6_) internal {
        address adapter = _adapter();
        _usdc.mint(_user, assets6_);
        vm.startPrank(_user);
        _usdc.approve(address(_vault), assets6_);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreCapitalFlowGatesLib.HyperCoreHypeBridgeTransferInTransit.selector, adapter)
        );
        _vault.deposit(assets6_, _user);
        vm.stopPrank();
    }

    /// @dev Passes the window of the open record without refreshing anything or running a Core block.
    function _passWindow() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
    }

    /// @dev Passes the window and refreshes: the open record must close (the delivery is already recorded).
    function _expectRefreshSettles() internal {
        _passWindow();
        assertTrue(_isPending(), "the record is still open before the refresh");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the refresh after the delivery closes the record");
    }

    /// @dev Expects a refresh of market 55 to be refused by the pending hook with the end of the window as data.
    function _expectRefreshRefused() internal {
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()));
        _refreshAndTotalAssets();
    }

    /// @dev End of the open record's window, read from the vault storage.
    function _pendingUntil() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
    }

    // ------------------------------------------------------------------
    // reads
    // ------------------------------------------------------------------

    /// @dev The adapter of the vault, read from the vault storage through the bridge fuse view.
    function _adapter() internal view returns (address) {
        ReadResult memory result = _vault.read(
            address(_bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.getAdapter, ())
        );
        return abi.decode(result.data, (address));
    }

    function _adapterPhase() internal view returns (IHyperCoreHypeBridgeAdapter.Phase) {
        return IHyperCoreHypeBridgeAdapter(_adapter()).getTransfer().phase;
    }

    function _hypeWei() internal view returns (uint256) {
        return HyperCoreLib.spotBalance(address(_vault), HYPE_TOKEN).total;
    }

    function _usdcWei() internal view returns (uint256) {
        return HyperCoreLib.spotBalance(address(_vault), USDC_TOKEN).total;
    }

    /// @dev HYPE on the HyperCore account of the adapter, in HyperCore wei.
    function _adapterCoreWei() internal view returns (uint256) {
        return HyperCoreLib.spotBalance(_adapter(), HYPE_TOKEN).total;
    }

    /// @dev Native HYPE on the adapter, in wei.
    function _adapterNativeWei() internal view returns (uint256) {
        return _adapter().balance;
    }

    function _adapterWhypeWei() internal view returns (uint256) {
        return _whype.balanceOf(_adapter());
    }

    function _vaultWhypeWei() internal view returns (uint256) {
        return _whype.balanceOf(address(_vault));
    }

    /// @dev The delivered counter as the fuse reads it: the adapter's `balanceOf(vault)`, in wei of WHYPE.
    function _deliveredWei() internal view returns (uint256) {
        return IHyperCoreHypeBridgeAdapter(_adapter()).balanceOf(address(_vault));
    }

    /// @dev The delivered counter as stored (slot 5), without the view's visible-debit inference.
    function _deliveredStored() internal view returns (uint256) {
        return uint256(vm.load(_adapter(), bytes32(DELIVERED_SLOT)));
    }

    function _rescueState() internal view returns (IHyperCoreHypeBridgeAdapter.RescueState memory) {
        return IHyperCoreHypeBridgeAdapter(_adapter()).getRescueState();
    }

    // ------------------------------------------------------------------
    // rescue, driven by the vault owner
    // ------------------------------------------------------------------

    function _requestRescue() internal {
        address adapter = _adapter();
        vm.prank(_owner);
        IHyperCoreHypeBridgeAdapter(adapter).requestRescue();
    }

    function _cancelRescue() internal {
        address adapter = _adapter();
        vm.prank(_owner);
        IHyperCoreHypeBridgeAdapter(adapter).cancelRescue();
    }

    function _rescueToVault(address token_) internal {
        address adapter = _adapter();
        vm.prank(_owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(token_);
    }

    function _rescueCoreToVault(uint64 tokenIndex_, uint64 amount_) internal {
        address adapter = _adapter();
        vm.prank(_owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueCoreToVault(tokenIndex_, amount_);
    }

    /// @dev Moves time to the first second at which an open rescue request may be executed.
    function _releaseTransit() internal {
        address adapter = _adapter();
        vm.prank(_owner);
        IHyperCoreHypeBridgeAdapter(adapter).releaseTransit();
    }

    function _warpRescueDelay() internal {
        vm.warp(_rescueState().executableAt);
    }

    // ------------------------------------------------------------------
    // reported value: what the vault stores for the two markets (no refresh)
    // ------------------------------------------------------------------

    /// @dev Stored market 55 value in vault underlying units (USDC, 6 decimals).
    function _stored55() internal view returns (uint256) {
        return _vault.totalAssetsInMarket(MARKET_ID);
    }

    /// @dev Stored market 7 value (the WHYPE balance of the vault) in vault underlying units.
    function _stored7() internal view returns (uint256) {
        return _vault.totalAssetsInMarket(UNDERLYING_MARKET_ID);
    }

    /// @dev The value the vault reports for the HYPE position: market 55 plus market 7.
    function _reportedUsd6() internal view returns (uint256) {
        return _stored55() + _stored7();
    }

    // ------------------------------------------------------------------
    // independent expectations (balances and the mark only, no valuation code)
    // ------------------------------------------------------------------

    /// @dev Value of Core spot balances in USDC with 6 decimals: both legs have 8 Core decimals, so
    ///      value6 = (usdcWei + hypeWei * mark) / 100, floored.
    function _coreUsd6(uint256 usdcWei_, uint256 hypeWei_) internal pure returns (uint256) {
        return (usdcWei_ + hypeWei_ * MARK_USD) / 100;
    }

    /// @dev Value of `whypeWei_` wei of WHYPE (18 decimals) at the mark in USDC with 6 decimals, floored.
    function _evmUsd6(uint256 whypeWei_) internal pure returns (uint256) {
        return (whypeWei_ * MARK_USD) / 1e12;
    }

    /// @dev Reported value computed from the live simulator balances of the vault and the WHYPE balance of the vault.
    function _expectedReportedUsd6() internal view returns (uint256) {
        return _coreUsd6(_usdcWei(), _hypeWei()) + _evmUsd6(_vaultWhypeWei());
    }

    /// @dev Value in USDC (6 decimals) of `coreWei_` HyperCore units of HYPE at the mark.
    function _hypeUsd6(uint256 coreWei_) internal pure returns (uint256) {
        return (coreWei_ * MARK_USD) / 100;
    }

    /// @dev USDC wei (8 decimals) moved by a fill of `sz_` (1e8 scale) at the simulator spot price.
    function _spotFillUsdcWei(uint64 sz_) internal pure returns (uint256) {
        return (uint256(sz_) * uint256(SPOT_PX_RAW) * 100) / 1e8;
    }

    /// @dev HYPE wei credited by a buy of `sz_`: the size minus the fee, taken in HYPE.
    function _buyNetHypeWei(uint64 sz_) internal pure returns (uint256) {
        return uint256(sz_) - (uint256(sz_) * SPOT_FEE) / FEE_DENOMINATOR;
    }

    /// @dev USDC wei credited by a sell of `sz_`: the proceeds minus the fee, taken in USDC.
    function _sellNetUsdcWei(uint64 sz_) internal pure returns (uint256) {
        uint256 proceeds = _spotFillUsdcWei(sz_);
        return proceeds - (proceeds * SPOT_FEE) / FEE_DENOMINATOR;
    }

    // ------------------------------------------------------------------
    // economic ledger (separate from the reported value)
    // ------------------------------------------------------------------

    /// @dev All HYPE that belongs to the vault or travels for it, in HyperCore wei: Core balances of the vault and of
    ///      the adapter, WHYPE on the vault and on the adapter, native HYPE on the adapter and native HYPE queued
    ///      for the Core credit in the CoreWriter. It reads balances only: it never reads a stored or reported
    ///      value. Between two snapshots it changes only by fees. The adapter reserve is part of the ledger from
    ///      the start, so a fee paid from the reserve shows as a drop.
    function _ledgerCoreWei() internal view returns (uint256) {
        return
            _hypeWei() +
            _adapterCoreWei() +
            _vaultWhypeWei() / WEI_PER_CORE_UNIT +
            _adapterWhypeWei() / WEI_PER_CORE_UNIT +
            _adapterNativeWei() / WEI_PER_CORE_UNIT +
            CORE_WRITER_ADDRESS.balance / WEI_PER_CORE_UNIT;
    }
}
