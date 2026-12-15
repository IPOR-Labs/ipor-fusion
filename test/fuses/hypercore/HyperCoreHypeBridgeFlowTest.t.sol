// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @notice Value of the vault along the full HYPE route on the offline HyperCore simulator: buy HYPE on Core,
///         Core to HyperEVM, HyperEVM to Core, sell. The real vault from the factory, the real hooks, both bridge
///         fuses and the real adapter run against the simulator with the real mark price feed.
/// @dev Two kinds of assertions, kept apart:
///      1. the reported value (stored market 55 plus market 7, read without a refresh) at every stage equals the row
///         of the accounting table, computed from simulator balances and the mark, never from valuation code: it is
///         unchanged toward Core, lower by the value in transit in the whole window toward HyperEVM, and equal to the
///         value before the transfer (minus fees) after the settlement;
///      2. the economic ledger (`_ledgerCoreWei`): HYPE of the vault, the adapter and in flight, in HyperCore wei,
///         changes only by fees, whatever the reported value says.
contract HyperCoreHypeBridgeFlowTest is HyperCoreHypeBridgeFlowTestBase {
    uint256 internal constant CORE_FUNDING = 20_000e6;
    /// @dev 100.5 HYPE in the 1e8 order scale (a multiple of the 0.01 HYPE lot).
    uint64 internal constant BUY_SZ = 100_5e7;
    uint64 internal constant BUY_LIMIT = 40_10e6;
    uint64 internal constant SELL_LIMIT = 39_90e6;
    /// @dev WHYPE already on the vault before the route (5 HYPE).
    uint256 internal constant WHYPE_START = 5e18;
    /// @dev 40 HYPE moved to HyperEVM and back, in HyperCore units and in wei.
    uint64 internal constant ROUTE_CORE_WEI = 40e8;
    uint256 internal constant ROUTE_EVM_WEI = 40e18;

    // ------------------------------------------------------------------
    // base wiring
    // ------------------------------------------------------------------

    function testBaseCreatesTheAdapterThroughTheCreationFuseAndBindsItToTheVault() public view {
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        assertEq(adapter.VAULT(), address(_vault), "the adapter is bound to the vault");
        assertEq(adapter.WHYPE(), address(_whype), "WHYPE");
        assertEq(adapter.HYPE_TOKEN_INDEX(), HYPE_TOKEN, "HYPE token index");
        assertTrue(adapter.isIdle(), "idle after creation");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the reserve is on the adapter's Core account");
        assertEq(_stored55(), 0, "nothing on Core yet");
        assertEq(_reportedUsd6(), 0, "no HYPE position yet");
    }

    function testBaseRescueHelpersDriveTheAdapterAsTheVaultOwner() public {
        _seedWhype(1e18);
        _giveCoreHype(1e8);
        assertEq(_deliveredWei(), 0, "nothing delivered yet");
        assertEq(_deliveredStored(), 0, "the stored counter is zero");

        _requestRescue();
        IHyperCoreHypeBridgeAdapter.RescueState memory state = _rescueState();
        assertEq(state.requestedBy, _owner, "the owner requested");
        assertEq(state.executableAt, block.timestamp + 7 days, "the delay is seven days");

        _warpRescueDelay();
        assertEq(block.timestamp, state.executableAt, "time is at the executable second");
        _cancelRescue();
        assertEq(_rescueState().requestedBy, address(0), "the request is cancelled");

        _requestRescue();
        _warpRescueDelay();
        vm.deal(_adapter(), 3e18);
        _rescueToVault(address(_whype));
        assertEq(_vaultWhypeWei(), 1e18 + 3e18, "the native balance reached the vault as WHYPE");
        assertEq(_adapterNativeWei(), 0, "no native HYPE left on the adapter");
        assertEq(_deliveredWei(), 0, "a rescue is not a delivery");
    }

    // ------------------------------------------------------------------
    // full route
    // ------------------------------------------------------------------

    function testReportedValueFollowsTheAccountingTableOnTheFullRoute() public {
        // one operator call for Core to EVM per leg (two) and one for EVM to Core
        vm.expectCall(_adapter(), abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.finalize.selector), 3);

        _seedWhype(WHYPE_START);
        _coreDeposit(CORE_FUNDING);
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "stage 0: value equals the balances");
        assertEq(_stored7(), _evmUsd6(WHYPE_START), "stage 0: market 7 prices the WHYPE on the vault");

        // buy HYPE on Core
        _tradeAndSettle(true, BUY_LIMIT, BUY_SZ);
        assertEq(_hypeWei(), _buyNetHypeWei(BUY_SZ), "HYPE bought, net of the fee");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "stage 1: value after the buy equals the balances");

        _routeToEvm();
        _routeToCore();

        // sell the HYPE rounded down to the lot
        uint64 sellSz = uint64((_hypeWei() / HYPE_LOT) * HYPE_LOT);
        assertGt(sellSz, 0, "something to sell");
        uint256 usdcBeforeSell = _usdcWei();
        uint256 hypeBeforeSell = _hypeWei();
        _tradeAndSettle(false, SELL_LIMIT, sellSz);
        assertEq(_hypeWei(), hypeBeforeSell - sellSz, "HYPE sold");
        assertEq(_usdcWei() - usdcBeforeSell, _sellNetUsdcWei(sellSz), "USDC credited net of the fee");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "stage 8: value after the sell equals the balances");
        assertEq(_stored7(), _evmUsd6(WHYPE_START), "the WHYPE on the vault is back to the start");
    }

    /// @dev Core to HyperEVM: two operator calls. Rows 5 to 7 of the accounting table.
    function _routeToEvm() internal {
        uint256 usdc = _usdcWei();
        uint256 hype = _hypeWei();
        uint256 whype = _vaultWhypeWei();
        uint256 valueBefore = _reportedUsd6();
        uint256 ledgerBefore = _ledgerCoreWei();
        uint256 counterBefore = _deliveredWei();
        uint256 transitUsd6 = _hypeUsd6(ROUTE_CORE_WEI);
        // the independent expectation for every stage of the window: HYPE in transit is counted zero times
        uint256 lowered = _coreUsd6(usdc, hype - ROUTE_CORE_WEI) + _evmUsd6(whype);
        assertEq(lowered, valueBefore - transitUsd6, "the independent row: lower by the value in transit");

        _exitBridge(ROUTE_CORE_WEI);
        assertTrue(_isPending(), "the transfer opens a record");
        assertEq(_reportedUsd6(), lowered, "after execute(exit): lower by the value in transit");
        assertEq(_stored55(), _coreUsd6(usdc, hype - ROUTE_CORE_WEI), "market 55 is S - A");
        assertEq(_stored7(), _evmUsd6(whype), "market 7 is W, not refreshed in the window");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: nothing moved yet");

        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), hype - ROUTE_CORE_WEI, "the Core debit of the vault");
        assertEq(
            _adapterCoreWei(),
            ADAPTER_RESERVE_WEI + ROUTE_CORE_WEI,
            "the HYPE reached the adapter's Core account"
        );
        assertEq(_reportedUsd6(), lowered, "after the first block: unchanged");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: moved to the adapter");

        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut),
            "first call bridges out"
        );
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterNativeWei(), ROUTE_EVM_WEI, "native HYPE delivered to the adapter");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the Core side of the adapter is back to the reserve");
        assertEq(_vaultWhypeWei(), whype, "the vault has not received WHYPE yet");
        assertEq(_reportedUsd6(), lowered, "after the delivery: still lower");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: native HYPE on the adapter");
        // the native HYPE sits on the adapter, the adapter has not paid the vault: the counter has not moved, so the
        // record stays open even after the window
        assertEq(_deliveredWei(), counterBefore, "the counter is unchanged before the adapter pays");
        _passWindow();
        _expectRefreshRefused();

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "second call pays");
        assertEq(_vaultWhypeWei(), whype + ROUTE_EVM_WEI, "WHYPE paid to the vault");
        assertEq(_adapterNativeWei(), 0, "no native HYPE left on the adapter");
        assertEq(_stored55(), _coreUsd6(usdc, hype - ROUTE_CORE_WEI), "before the settlement: market 55 is S - A");
        assertEq(_stored7(), _evmUsd6(whype), "before the settlement: market 7 is not refreshed");
        assertEq(_reportedUsd6(), lowered, "after both calls, before the settlement: still lower");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: WHYPE on the vault");
        assertEq(_deliveredWei(), counterBefore + ROUTE_EVM_WEI, "the counter grew by the delivery");
        assertEq(_deliveredStored(), counterBefore + ROUTE_EVM_WEI, "the stored counter grew by the delivery");
        _expectRefreshSettles();

        _settleWindow();
        assertEq(_stored55(), _coreUsd6(usdc, hype - ROUTE_CORE_WEI), "settled: market 55 is S - A");
        assertEq(_stored7(), _evmUsd6(whype + ROUTE_EVM_WEI), "settled: market 7 is W + A");
        assertEq(_reportedUsd6(), valueBefore, "settled: the value before the transfer, no bridge fee");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "settled: equals the balances");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: unchanged, no fee");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free for the next transfer");
    }

    /// @dev HyperEVM to Core: one operator call. Rows 1 to 3 of the accounting table.
    function _routeToCore() internal {
        uint256 usdc = _usdcWei();
        uint256 hype = _hypeWei();
        uint256 whype = _vaultWhypeWei();
        uint256 valueBefore = _reportedUsd6();
        uint256 ledgerBefore = _ledgerCoreWei();
        uint256 counterBefore = _deliveredWei();
        uint256 transitUsd6 = _hypeUsd6(ROUTE_CORE_WEI);

        _enterBridge(ROUTE_EVM_WEI);
        assertTrue(_isPending(), "the transfer opens a record");
        assertEq(_stored55(), _coreUsd6(usdc, hype + ROUTE_CORE_WEI), "after execute(enter): market 55 is S + A");
        assertEq(_stored55(), _coreUsd6(usdc, hype) + transitUsd6, "market 55 is S plus the value in transit");
        assertEq(_stored7(), _evmUsd6(whype - ROUTE_EVM_WEI), "market 7 is W - A through the dependency");
        assertEq(_reportedUsd6(), valueBefore, "after execute(enter): unchanged");
        assertEq(_vaultWhypeWei(), whype - ROUTE_EVM_WEI, "WHYPE left the vault");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: in flight to Core");

        CoreSimulatorLib.nextBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + ROUTE_CORE_WEI, "the credit reached the adapter's account");
        assertEq(_adapterNativeWei(), 0, "no native HYPE on the adapter");
        assertEq(_reportedUsd6(), valueBefore, "after the credit: unchanged");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: on the adapter's Core account");
        // the credit reached the adapter but nothing was forwarded to the vault: no delivery yet, so the record
        // stays open even after the window
        assertEq(_deliveredWei(), counterBefore, "the counter is unchanged before the forward");
        _passWindow();
        _expectRefreshRefused();

        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "one call forwards"
        );
        // the forward is submitted, its debit is not visible yet: still no delivery
        assertEq(_deliveredWei(), counterBefore, "the counter is unchanged while the debit is not visible");
        _passWindow();
        _expectRefreshRefused();
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), hype + ROUTE_CORE_WEI, "HYPE on the vault's Core account");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the adapter is back to the reserve");
        assertEq(_reportedUsd6(), valueBefore, "after the forward, before the settlement: unchanged");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: on the vault's Core account");
        // the debit is visible: the delivery counts and the record closes at the next refresh
        assertEq(_deliveredWei(), counterBefore + ROUTE_EVM_WEI, "the counter shows the delivery");
        _expectRefreshSettles();

        _settleWindow();
        assertEq(_stored55(), _coreUsd6(usdc, hype + ROUTE_CORE_WEI), "settled: market 55 is live");
        assertEq(_stored7(), _evmUsd6(whype - ROUTE_EVM_WEI), "settled: market 7 is W - A");
        assertEq(_reportedUsd6(), valueBefore, "settled: the value before the transfer, no bridge fee");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "settled: equals the balances");
        assertEq(_ledgerCoreWei(), ledgerBefore, "ledger: unchanged, no fee");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free for the next transfer");
    }

    // ------------------------------------------------------------------
    // after the settlement
    // ------------------------------------------------------------------

    function testValueAfterSettlementOnEvmHoldsAtTheNextExecuteAndAtAUserDeposit() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(100e8);
        uint256 valueBefore = _reportedUsd6();
        assertEq(valueBefore, _coreUsd6(0, 100e8) + _evmUsd6(WHYPE_START), "start value");

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "settled value");

        // a user deposit refreshes market 55 and, through the dependency, market 7: the value stays
        uint256 idleBefore = _usdc.balanceOf(address(_vault));
        uint256 expectedNav = idleBefore + _coreUsd6(0, 60e8) + _evmUsd6(WHYPE_START + ROUTE_EVM_WEI);
        assertEq(_vault.totalAssets(), expectedNav, "NAV before the deposit, from the balances");
        uint256 supplyBefore = _vault.totalSupply();
        uint256 shares = _userDeposit(1_000e6);
        assertEq(shares, _sharesFor(1_000e6, supplyBefore, expectedNav), "shares priced on the full NAV");
        assertEq(_reportedUsd6(), valueBefore, "value after the user deposit");
        assertEq(_vault.totalAssets(), expectedNav + 1_000e6, "NAV after the deposit");

        // the next execute: a transfer back to Core starts from the same value and keeps it
        _enterBridge(ROUTE_EVM_WEI);
        assertEq(_reportedUsd6(), valueBefore, "value after the next execute");
        assertEq(_stored55(), _coreUsd6(0, 60e8 + ROUTE_CORE_WEI), "market 55 is S + A");
        assertEq(_stored7(), _evmUsd6(WHYPE_START), "market 7 is W - A");
    }

    /// @dev ERC-4626 conversion with the vault's decimals offset, floor rounding: assets * (supply + 10^offset) / (nav + 1).
    function _sharesFor(uint256 assets_, uint256 supply_, uint256 nav_) internal view returns (uint256) {
        uint256 offset = uint256(_vault.decimals()) - uint256(_usdc.decimals());
        return (assets_ * (supply_ + 10 ** offset)) / (nav_ + 1);
    }

    // ------------------------------------------------------------------
    // fees
    // ------------------------------------------------------------------

    function testBridgeOutFeeIsPaidFromTheAdapterReserveAndNotFromTheVault() public {
        uint64 fee = 50_000;
        _hyperCore.setHypeBridgeOutFee(fee);
        _seedWhype(WHYPE_START);
        _giveCoreHype(100e8);
        uint256 valueBefore = _reportedUsd6();
        uint256 ledgerBefore = _ledgerCoreWei();

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        _settleWindow();

        assertEq(
            _adapterCoreWei(),
            ADAPTER_RESERVE_WEI - fee,
            "the fee is charged on top of the amount to the adapter"
        );
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the vault receives the full amount");
        assertEq(_hypeWei(), 100e8 - ROUTE_CORE_WEI, "the vault is debited the amount only");
        assertEq(_ledgerCoreWei(), ledgerBefore - fee, "ledger: lower by exactly the fee");
        assertEq(_reportedUsd6(), valueBefore, "reported value: the vault pays no bridge-out fee");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    // ------------------------------------------------------------------
    // number of operator calls
    // ------------------------------------------------------------------

    function testNextTransferToCoreStartsRightAfterTheVisibleDebitWithoutAnOperatorCall() public {
        // the only operator calls of the test are the forward of the first transfer and, at the end, the forward of
        // the second one; starting the second transfer needs none
        vm.expectCall(_adapter(), abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.finalize.selector), 2);

        _seedWhype(10e18);
        _giveCoreHype(1e8);

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "one call forwards"
        );
        CoreSimulatorLib.nextBlock();
        _settleWindow();
        assertEq(_hypeWei(), 1e8 + 2e8, "the first transfer arrived");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the debit is visible: the adapter is free");

        // the second transfer starts at once: no sweep, no finalize
        _enterBridge(2e18);
        assertTrue(_isPending(), "the second transfer opened a record");
        IHyperCoreHypeBridgeAdapter.TransferState memory state = IHyperCoreHypeBridgeAdapter(_adapter()).getTransfer();
        assertEq(uint8(state.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit), "new transfer");
        assertEq(state.amount, 2e8, "amount of the second transfer");
        assertEq(state.coreBaseline, ADAPTER_RESERVE_WEI, "the snapshot is taken after the visible debit");
        assertEq(_vaultWhypeWei(), 6e18, "WHYPE left the vault twice");

        // the record waits for the adapter's counter: the base includes the first forward (resolved, not recorded yet)
        assertEq(uint8(_recordEffectKind()), uint8(HyperCorePendingLib.EFFECT_EVM_BALANCE), "counter record");
        assertEq(_recordEffectEvmAsset(), _adapter(), "the effect asset is the adapter");
        assertEq(_recordExpectedBalance(), 2 * 2e18, "the threshold counts the first forward plus the second");

        // after its window the record stays pending: the first delivery does not settle it
        _passWindow();
        CoreSimulatorLib.nextBlock();
        _expectRefreshRefused();
        assertEq(_deliveredWei(), 2e18, "only the first delivery is counted");
        assertTrue(_isPending(), "the first delivery does not settle the second record");

        // the second forward's debit becomes visible: the counter reaches the threshold and the record settles
        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "the second forward"
        );
        CoreSimulatorLib.nextBlock();
        assertEq(_deliveredWei(), 2 * 2e18, "the second delivery is visible");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the second record settled on the second delivery");
    }

    function _recordEffectKind() private view returns (uint8) {
        return uint8(uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + 6))));
    }

    function _recordEffectEvmAsset() private view returns (address) {
        return address(uint160(uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + 6))) >> 72));
    }

    function _recordExpectedBalance() private view returns (uint256) {
        return uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + 8)));
    }

    // ------------------------------------------------------------------
    // pinned limitation: a vault without the dependency 55 -> 7
    // ------------------------------------------------------------------

    function testWithoutDependencyHypeInTransitToCoreIsCountedTwiceUntilMarketSevenIsRefreshed() public {
        _setDependency(false);
        _seedWhype(WHYPE_START);
        _giveCoreHype(100e8);
        uint256 valueBefore = _reportedUsd6();
        uint256 transitUsd6 = _hypeUsd6(2e8);
        uint256 navBefore = _vault.totalAssets();

        _enterBridge(2e18);
        assertEq(_stored55(), _coreUsd6(0, 100e8 + 2e8), "market 55 counts the HYPE in transit");
        assertEq(_stored7(), _evmUsd6(WHYPE_START), "market 7 still counts the WHYPE that already left");
        assertEq(_reportedUsd6(), valueBefore + transitUsd6, "reported value overstated by the value in transit");
        assertEq(_vault.totalAssets(), navBefore + transitUsd6, "NAV overstated by the same amount");

        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        _settleWindow();
        assertEq(_hypeWei(), 102e8, "the HYPE arrived on Core");
        assertEq(_reportedUsd6(), valueBefore + transitUsd6, "after the settlement market 7 is still stale");
        assertEq(_expectedReportedUsd6(), valueBefore, "the true value is the value before the transfer");

        _refreshMarkets();
        assertEq(_reportedUsd6(), valueBefore, "an explicit refresh of market 7 restores the value");
    }

    function testWithoutDependencyHypeReturnedToEvmIsCountedZeroTimesUntilMarketSevenIsRefreshed() public {
        _setDependency(false);
        _seedWhype(WHYPE_START);
        _giveCoreHype(100e8);
        uint256 valueBefore = _reportedUsd6();
        uint256 transitUsd6 = _hypeUsd6(ROUTE_CORE_WEI);

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        _settleWindow();
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the WHYPE arrived on the vault");
        assertEq(_stored7(), _evmUsd6(WHYPE_START), "market 7 does not see the arrival");
        assertEq(_reportedUsd6(), valueBefore - transitUsd6, "reported value understated by the value that arrived");
        assertEq(_expectedReportedUsd6(), valueBefore, "the true value is the value before the transfer");

        _refreshMarkets();
        assertEq(_reportedUsd6(), valueBefore, "an explicit refresh of market 7 restores the value");
    }
}
