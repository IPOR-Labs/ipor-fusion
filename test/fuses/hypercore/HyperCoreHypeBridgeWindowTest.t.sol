// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IFuseCommon} from "../../../contracts/fuses/IFuseCommon.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {
    HyperCoreHypeBridgeFuse,
    HyperCoreHypeBridgeFuseEnterData,
    HyperCoreHypeBridgeFuseExitData
} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSendAssetData
} from "../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {FeeManager} from "../../../contracts/managers/fee/FeeManager.sol";
import {FeeAccount} from "../../../contracts/managers/fee/FeeAccount.sol";
import {RecipientFee} from "../../../contracts/managers/fee/FeeManagerFactory.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {
    Erc4626SupplyFuse,
    Erc4626SupplyFuseEnterData,
    Erc4626SupplyFuseExitData
} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";

/// @notice Stand-in for a fuse that moves WHYPE out of the vault (a deposit into a lending market, for example).
///         It lives in market 7, which prices the WHYPE of the vault.
contract HyperCoreHypeBridgeWindowWhypeOutflowFuse is IFuseCommon {
    using SafeERC20 for IERC20;

    uint256 public immutable MARKET_ID;
    address public immutable WHYPE;
    address public immutable SINK;

    constructor(uint256 marketId_, address whype_, address sink_) {
        MARKET_ID = marketId_;
        WHYPE = whype_;
        SINK = sink_;
    }

    /// @notice Sends `amount_` of WHYPE from the vault (delegatecall context) to the sink
    function enter(uint256 amount_) external {
        IERC20(WHYPE).safeTransfer(SINK, amount_);
    }
}

/// @notice The window rules and the recovery paths of the HYPE bridge on the offline HyperCore simulator: what is
///         refused while a transfer is open, what passes, what happens when the transfer is never closed and the
///         record times out, what the operator can do when HyperCore rejects an action or delivers less than expected,
///         and that WHYPE moving in and out of the vault inside the window, a HYPE credit from another source and the
///         sweeps of the adapter neither settle nor delay the record, which closes only with the adapter's delivery.
/// @dev Reported values are compared with balances read from the simulator and the token, never with valuation code.
///      Refusals are asserted with their full revert data and "no action sent" with `vm.expectCall(.., 0)` or with
///      unchanged state, never with a mock counter after a revert. Tests whose name contains `Pinned` assert an
///      effect that is accepted behaviour (it is described in the comment of the test, not a defect).
///      Facts the tests rely on:
///      - the default transfer timeout is 600 s after the record is opened (no `TransferTimeoutSeconds` grant);
///      - a bridge-out of HYPE charges the sender a fee in HYPE on top of the amount (`setHypeBridgeOutFee`), and the
///        simulator drops an action whose amount plus fee exceeds the sender balance; the simulator block does not
///        revert on a dropped action only after `setRevertOnFailure(false)`;
///      - a resubmission sends `max(amount, balance - amount + 1)` so the old and the new action cannot both fit.
contract HyperCoreHypeBridgeWindowTest is HyperCoreHypeBridgeFlowTestBase {
    /// @dev HYPE on the Core account of the vault at the start of most tests (100 HYPE).
    uint64 internal constant HYPE_START = 100e8;
    /// @dev WHYPE already on the vault before a transfer (5 HYPE).
    uint256 internal constant WHYPE_START = 5e18;
    /// @dev 40 HYPE moved to HyperEVM, in HyperCore units and in wei.
    uint64 internal constant ROUTE_CORE_WEI = 40e8;
    uint256 internal constant ROUTE_EVM_WEI = 40e18;
    /// @dev Time that passes the default transfer timeout (600 s).
    uint256 internal constant TIMEOUT_PASS = 601;
    /// @dev Time that passes the retry delay of the adapter (10 s).
    uint256 internal constant RETRY_PASS = 10;
    /// @dev Quiet delay of the adapter.
    uint256 internal constant QUIET_PASS = 3600;
    uint256 internal constant RECORD_WORDS = 20;
    uint256 internal constant NONCE_SLOT_OFFSET = 5;

    uint64 internal constant LIMIT_PX_BUY = 45e8;
    uint64 internal constant LIMIT_PX_SELL = 35e8;
    /// @dev Perp short of 10 HYPE (1000 lots at szDecimals 2), reduced by 4 HYPE.
    uint64 internal constant SZ_SHORT = 10e8;
    uint64 internal constant SZ_REDUCE = 4e8;
    uint256 internal constant PERP_MARGIN = 5_000e6;
    uint256 internal constant CORE_FUNDING = 20_000e6;

    address internal _guardian = makeAddr("GUARDIAN");
    address internal _sink = makeAddr("WHYPE_SINK");

    // ------------------------------------------------------------------
    // window: what is refused and what passes
    // ------------------------------------------------------------------

    function testWindowToCoreRefusesEveryOtherActionAndNothingReachesCore() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);

        _enterBridge(2e18);
        assertTrue(_isPending(), "the transfer opened a record");
        _assertWindowRefusals(HYPE_START, ADAPTER_RESERVE_WEI + 2e8);
    }

    function testWindowToEvmRefusesEveryOtherActionAndNothingReachesCore() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);

        _exitBridge(ROUTE_CORE_WEI);
        assertTrue(_isPending(), "the transfer opened a record");
        _assertWindowRefusals(HYPE_START - ROUTE_CORE_WEI, ADAPTER_RESERVE_WEI + ROUTE_CORE_WEI);
    }

    function _assertWindowRefusals(uint64 expectedVaultHype_, uint64 expectedAdapterCore_) internal {
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        bytes memory pendingErr = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            _pendingUntil()
        );
        bytes32 recordBefore = _recordHash();
        bytes32 transferBefore = keccak256(abi.encode(adapter.getTransfer()));
        uint256 vaultWhypeBefore = _vaultWhypeWei();
        uint256 adapterWhypeBefore = _adapterWhypeWei();
        uint256 storedBefore = _reportedUsd6();

        // no refused call may reach CoreWriter
        vm.expectCall(CORE_WRITER_ADDRESS, abi.encodeWithSignature("sendRawAction(bytes)"), 0);

        // straight to the vault: the hook refuses every action of the batch, whatever the fuse
        vm.expectRevert(pendingErr);
        _vault.execute(_depositActions(1_000e6));
        vm.expectRevert(pendingErr);
        _vault.execute(_sendActions());
        vm.expectRevert(pendingErr);
        _vault.execute(_spotOrder(true, 40_10e6, 1e8, _nextCloid));
        // a second transfer, in both directions
        vm.expectRevert(pendingErr);
        _enterBridge(1e18);
        vm.expectRevert(pendingErr);
        _exitBridge(1e8);

        // through the entry contract of IL-9778: the bridge fuses carry no pending-safe marker
        vm.expectRevert(_notAllowed(0, address(_bridgeFuse), HyperCoreHypeBridgeFuse.enter.selector));
        _entry.execute(
            address(_vault),
            _bridgeAction(
                abi.encodeWithSelector(
                    HyperCoreHypeBridgeFuse.enter.selector,
                    HyperCoreHypeBridgeFuseEnterData({amount: 1e18})
                )
            )
        );
        vm.expectRevert(_notAllowed(0, address(_bridgeFuse), HyperCoreHypeBridgeFuse.exit.selector));
        _entry.execute(
            address(_vault),
            _bridgeAction(
                abi.encodeWithSelector(
                    HyperCoreHypeBridgeFuse.exit.selector,
                    HyperCoreHypeBridgeFuseExitData({amountWei: 1e8})
                )
            )
        );
        vm.expectRevert(_notAllowed(0, address(_depositFuse), HyperCoreDepositFuse.enter.selector));
        _entry.execute(address(_vault), _depositActions(1_000e6));
        vm.expectRevert(_notAllowed(0, address(_spotFuse), HyperCoreSpotOrderFuse.enter.selector));
        _entry.execute(address(_vault), _spotOrder(true, 40_10e6, 1e8, _nextCloid));

        // users and the public refresh wait for the window
        _usdc.mint(_secondUser, 2_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 2_000e6);
        vm.expectRevert(pendingErr);
        _vault.deposit(1_000e6, _secondUser);
        vm.expectRevert(pendingErr);
        _vault.mint(1_000e18, _secondUser);
        vm.stopPrank();
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.withdraw(1_000e6, _user, _user);
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.redeem(1_000e18, _user, _user);
        _expectRefreshRefused();

        // nothing was recorded, nothing moved
        assertEq(_recordHash(), recordBefore, "no new record and no change of the open one");
        assertEq(keccak256(abi.encode(adapter.getTransfer())), transferBefore, "the adapter state is untouched");
        assertEq(_vaultWhypeWei(), vaultWhypeBefore, "no WHYPE moved on the vault");
        assertEq(_adapterWhypeWei(), adapterWhypeBefore, "no WHYPE moved on the adapter");
        assertEq(_reportedUsd6(), storedBefore, "the stored values are untouched");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), expectedVaultHype_, "only the transfer itself moved HYPE on the vault");
        assertEq(_adapterCoreWei(), expectedAdapterCore_, "only the transfer itself moved HYPE on the adapter");
        assertEq(_usdcWei(), 0, "no refused action reached Core: USDC");
    }

    function testPerpReductionThroughTheEntryContractPassesInTheBridgeWindow() public {
        _seedWhype(WHYPE_START);
        _coreDeposit(CORE_FUNDING);
        _giveCoreHype(HYPE_START);

        // a short of 10 HYPE opened outside any window
        _vault.execute(_marginActions(PERP_MARGIN));
        _settleWindow();
        CoreSimulatorLib.forcePerpLeverage(address(_vault), HYPE_PERP, 10);
        _vault.execute(_perpOrder(false, LIMIT_PX_SELL, SZ_SHORT, false, 1));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -1_000, "setup: short of 10 HYPE");
        vm.roll(block.number + 1);

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertTrue(_isPending(), "the bridge window is open");
        uint64 untilBefore = _pendingUntil();
        uint256 nonceBefore = _nonce();

        // the reduce-only order passes through the entry contract
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCoreOrderFuse.HyperCoreOrderFuseEnter(
            address(_orderFuse),
            HYPE_PERP,
            true,
            LIMIT_PX_BUY,
            SZ_REDUCE,
            true,
            HyperCoreLib.TIF_IOC,
            2
        );
        _entry.execute(address(_vault), _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, true, 2));
        assertEq(_szi(), -1_000, "the reduction is queued, not yet executed");
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -600, "the short was reduced from 10 to 6 HYPE");
        assertTrue(_isPending(), "the window is still open");
        assertEq(_pendingUntil(), untilBefore, "the reduction left the window end alone");
        assertEq(_nonce(), nonceBefore, "the reduction opened no record");

        // the bridge transfer is unaffected and closes
        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "one call forwards"
        );
        CoreSimulatorLib.nextBlock();
        _settleWindow();
        assertEq(_hypeWei(), HYPE_START + 2e8, "the HYPE arrived on the vault's Core account");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free again");
    }

    // ------------------------------------------------------------------
    // timeout without closing: the three cases
    // ------------------------------------------------------------------

    /// @dev Case 1, toward HyperEVM. The stored value already excludes the HYPE in transit (`S - A`) and the live
    ///      value of the vault excludes it too, so the timeout changes nothing and the NAV breaker does not react.
    ///      The record settles at the timeout, but the transit gate keeps deposits and withdrawals closed while the
    ///      adapter holds the amount, so nothing is priced on the lowered value. After the close a deposit is priced
    ///      on the full value.
    function testTimeoutOnEvmWithoutClosingKeepsTheFlowsClosedUntilTheTransferIsClosed() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        uint256 valueBefore = _reportedUsd6();
        uint256 transitUsd6 = _hypeUsd6(ROUTE_CORE_WEI);

        _exitBridge(ROUTE_CORE_WEI);
        assertEq(_reportedUsd6(), valueBefore - transitUsd6, "after execute: lower by the value in transit");
        CoreSimulatorLib.nextBlock();

        _passTransferTimeout();
        uint256 nav = _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record without the effect");
        assertEq(_reportedUsd6(), valueBefore - transitUsd6, "the timeout changed nothing: still lower by A");
        assertEq(
            _reportedUsd6(),
            _expectedReportedUsd6(),
            "equals the balances: the HYPE at the adapter is not counted"
        );
        assertEq(nav, _usdc.balanceOf(address(_vault)) + _reportedUsd6(), "NAV: idle plus the lowered markets");
        assertEq(uint8(_adapterPhase()), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit), "not closed");

        // a deposit after the timeout is refused: the amount is at the adapter and the value does not count it
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isTransferInTransit(), "in transit");
        _expectUserDepositRefusedInTransit(1_000e6);

        // the gate stays closed after the bridge-out too, until the payout
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        _expectUserDepositRefusedInTransit(1_000e6);
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertFalse(IHyperCoreHypeBridgeAdapter(_adapter()).isTransferInTransit(), "paid to the vault");
        assertEq(_reportedUsd6(), valueBefore - transitUsd6, "paid, but market 7 is not refreshed yet");
        _refreshMarkets();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer is back");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the vault received the WHYPE");

        // the first deposit after the close is priced on the full value
        uint256 supply = _vault.totalSupply();
        uint256 shares = _userDeposit(1_000e6);
        assertEq(shares, _sharesFor(1_000e6, supply, nav + transitUsd6), "shares priced on the full NAV");
    }

    /// @dev Case 2, toward Core, amount above the fall threshold: the stored value is `S + A`, the vault's live value
    ///      is `S` while the HYPE sits on the adapter. A fall of more than 50% reverts the first refresh after the
    ///      timeout and every flow behind it; the adapter step restores the live value and the refresh passes.
    function testTimeoutOnCoreWithLargeAmountRevertsTheRefreshUntilTheAdapterIsFinalized() public {
        _seedWhype(10e18);
        _giveCoreHype(1e8);
        uint256 valueBefore = _reportedUsd6();
        assertEq(_stored55(), _hypeUsd6(1e8), "S is 1 HYPE");

        _enterBridge(2e18);
        assertEq(_stored55(), _hypeUsd6(3e8), "after execute: S + A");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 1e8, "the vault itself holds S only");

        _passTransferTimeout();
        bytes memory jump = _navJumpError(_hypeUsd6(3e8), _hypeUsd6(1e8));
        vm.expectRevert(jump);
        _refreshAndTotalAssets();
        assertTrue(_isPending(), "the revert rolled the settlement back");

        // the flows stand: a deposit is refused by the transit gate before any pricing, `execute` by the breaker
        _expectUserDepositRefusedInTransit(1_000e6);
        vm.expectRevert(jump);
        _vault.execute(_depositActions(1_000e6));

        // the adapter step restores the live value; the refresh passes and the value is the value before
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forwards");
        CoreSimulatorLib.nextBlock();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "settled");
        assertEq(_hypeWei(), 3e8, "the HYPE is on the vault's Core account");
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Case 3, toward Core, `0.5 * S < A <= S`: the fall is inside the threshold, so the first refresh after the
    ///      timeout stores the lower value `S`. The later close is a jump up of `A` over `S` that exceeds the same
    ///      threshold, so closing alone does not restore the refresh; a higher `MaxNavJumpBps` (by the fuse manager)
    ///      does.
    function testTimeoutOnCoreWithMediumAmountStoresTheLowerValueAndTheClosingJumpNeedsAHigherLimit() public {
        _seedWhype(10e18);
        _giveCoreHype(4e8);
        uint256 valueBefore = _reportedUsd6();

        _enterBridge(3e18);
        assertEq(_stored55(), _hypeUsd6(7e8), "after execute: S + A");
        CoreSimulatorLib.nextBlock();

        _passTransferTimeout();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_stored55(), _hypeUsd6(4e8), "the refresh stored the lower value S");
        assertEq(_reportedUsd6(), valueBefore - _hypeUsd6(3e8), "reported lower by A: the HYPE is on the adapter");

        // closing the transfer is a jump up of 75% of the stored value: the refresh reverts
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forwards");
        CoreSimulatorLib.nextBlock();
        bytes memory jump = _navJumpError(_hypeUsd6(4e8), _hypeUsd6(7e8));
        vm.expectRevert(jump);
        _refreshAndTotalAssets();
        _usdc.mint(_user, 1_000e6);
        vm.startPrank(_user);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(jump);
        _vault.deposit(1_000e6, _user);
        vm.stopPrank();

        // a higher limit from the fuse manager restores the refresh
        _grantExtraConfig(HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps, 8_000);
        _refreshAndTotalAssets();
        assertEq(_stored55(), _hypeUsd6(7e8), "the full value is stored");
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Case 3 with a small amount (`A <= 0.5 * S`): the value falls and comes back inside the threshold, so the
    ///      breaker never reacts.
    function testTimeoutOnCoreWithSmallAmountFallsAndReturnsWithoutTheBreaker() public {
        _seedWhype(10e18);
        _giveCoreHype(4e8);
        uint256 valueBefore = _reportedUsd6();

        _enterBridge(1e18);
        CoreSimulatorLib.nextBlock();
        _passTransferTimeout();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_stored55(), _hypeUsd6(4e8), "the refresh stored S");
        assertEq(_reportedUsd6(), valueBefore - _hypeUsd6(1e8), "reported lower by A");

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forwards");
        CoreSimulatorLib.nextBlock();
        _refreshAndTotalAssets();
        assertEq(_stored55(), _hypeUsd6(5e8), "the value returned");
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    // ------------------------------------------------------------------
    // recovery: an action rejected by HyperCore, the fee against the amount
    // ------------------------------------------------------------------

    /// @dev The adapter's reserve (1 HYPE) is below the fee (1.5 HYPE), so the bridge-out of 3 HYPE is dropped. A
    ///      resubmission before the retry delay is refused, one after it is sent but dropped again while the reserve
    ///      is short, and after the reserve is topped up to the fee the amount (3 HYPE) is above the fee, so the
    ///      resubmission executes and the transfer closes. The adapter is free only after the quiet delay.
    function testRejectedBridgeOutIsResubmittedAfterTheReserveIsToppedUpWhenTheFeeIsBelowTheAmount() public {
        uint64 amount = 3e8;
        uint64 fee = 15e7;
        IHyperCoreHypeBridgeAdapter adapter = _startRejectedBridgeOut(fee, amount);
        uint256 valueBefore = _reportedUsd6() + _hypeUsd6(amount);

        // before the retry delay there is nothing to do
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "waiting for the delay");
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();

        // without a top-up the resubmission is dropped again
        _resubmit(adapter, amount);
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount, "dropped again: no debit");
        assertEq(_adapterNativeWei(), 0, "dropped again: nothing delivered");

        // top up the reserve to the fee: the amount is above the fee, so the resubmission has the same amount
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, uint64(fee) + amount);
        _resubmit(adapter, amount);
        assertEq(_adapterCoreWei(), 0, "executed: the amount and the fee are debited");
        assertEq(_adapterNativeWei(), 3e18, "delivered");

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + 3e18, "the vault received the WHYPE");
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer: the fee was paid by the adapter");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");

        // the resubmission starts the quiet delay
        assertFalse(adapter.isIdle(), "busy until the quiet delay has passed");
        vm.warp(block.timestamp + QUIET_PASS);
        CoreSimulatorLib.nextBlock();
        assertTrue(adapter.isIdle(), "free after the quiet delay");
    }

    /// @dev Pinned limitation: when the fee is equal to the amount, no top-up of the reserve makes a resubmission
    ///      executable (the amount of the resubmission is chosen so that it cannot fit next to the old action, and
    ///      then the fee does not fit next to it). Lowering the fee executes it.
    function testFeeEqualToTheAmountNeverExecutesAtAnyTopUpUntilTheFeeDrops() public {
        _assertUnexecutableUntilTheFeeDrops(3e8);
    }

    /// @dev Pinned limitation, as above, for a fee above the amount.
    function testFeeAboveTheAmountNeverExecutesAtAnyTopUpUntilTheFeeDrops() public {
        _assertUnexecutableUntilTheFeeDrops(4e8);
    }

    function _assertUnexecutableUntilTheFeeDrops(uint64 fee_) internal {
        uint64 amount = 3e8;
        IHyperCoreHypeBridgeAdapter adapter = _startRejectedBridgeOut(fee_, amount);
        uint256 valueBefore = _reportedUsd6() + _hypeUsd6(amount);

        // a reserve equal to the fee: the resubmission of `reserve + 1` does not fit next to the fee
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, fee_ + amount);
        _resubmit(adapter, fee_ + 1);
        assertEq(_adapterCoreWei(), uint256(fee_) + amount, "dropped: no debit");
        assertEq(_adapterNativeWei(), 0, "dropped: nothing delivered");

        // a reserve above the amount: the resubmission takes nearly the whole balance and still does not fit
        uint64 largeReserve = 10e8;
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, largeReserve + amount);
        _resubmit(adapter, largeReserve + 1);
        assertEq(_adapterCoreWei(), uint256(largeReserve) + amount, "dropped: no debit");
        assertEq(_adapterNativeWei(), 0, "dropped: nothing delivered");

        // the fee drops: the next resubmission executes
        _hyperCore.setHypeBridgeOutFee(0);
        _resubmit(adapter, largeReserve + 1);
        assertEq(_adapterCoreWei(), uint256(amount) - 1, "executed: amount debited, no fee");
        uint256 delivered = (uint256(largeReserve) + 1) * 1e10;
        assertEq(_adapterNativeWei(), delivered, "the whole resubmitted amount was delivered");

        // the adapter pays exactly the transfer; the surplus stays on the adapter (pinned: it is the reserve that
        // the large resubmission sent out)
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + 3e18, "the vault received exactly the transfer amount");
        assertEq(_adapterNativeWei(), delivered - 3e18, "the surplus stays on the adapter as native HYPE");
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
    }

    /// @dev The adapter holds native HYPE from before the transfer. The delivery is reduced after it arrived (what
    ///      the adapter holds is still more than the amount, but less than the baseline plus the amount): the
    ///      transfer does not finish from the reserve, the vault is not paid and the window stays open. Restoring the
    ///      delivery lets it finish and pays exactly the amount.
    function testReducedDeliveryDoesNotFinishTheTransferFromTheNativeReserve() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        uint256 reserveNative = 3e18;
        vm.deal(address(adapter), reserveNative);
        uint256 valueBefore = _reportedUsd6();

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        uint256 delivered = reserveNative + ROUTE_EVM_WEI;
        assertEq(_adapterNativeWei(), delivered, "the delivery arrived on top of the reserve");

        // one HyperCore unit of wei less than expected
        vm.deal(address(adapter), delivered - 1e10);
        assertGt(_adapterNativeWei(), ROUTE_EVM_WEI, "the adapter holds more than the amount");
        assertEq(
            uint8(adapter.nextStep()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.Wait),
            "the baseline is not reached"
        );
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();
        assertEq(_vaultWhypeWei(), WHYPE_START, "the vault was not paid from the reserve");
        assertEq(_adapterWhypeWei(), 0, "nothing wrapped");
        _expectRefreshRefused();

        // the delivery is restored: the transfer finishes and pays exactly the amount
        vm.deal(address(adapter), delivered);
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the vault received exactly the amount");
        assertEq(_adapterNativeWei(), reserveNative, "the reserve is untouched");
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
        assertTrue(adapter.isIdle(), "the adapter is free");
    }

    /// @dev The vault's own spot send to the adapter is dropped by HyperCore (the simulator has no switch for a
    ///      rejection, so the HYPE of the vault is removed before the Core block and put back after it). The adapter
    ///      waits for a credit that never comes: it cannot be finalized, abandoned too early, nor does a new transfer
    ///      start. After the quiet delay the operator abandons it, the next transfer runs and the value is right.
    function testRejectedVaultActionIsAbandonedAfterTheQuietDelayAndTheNextTransferRuns() public {
        _allowRejectedActions();
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        uint64 amount = 10e8;
        uint256 amountEvm = 10e18;
        uint256 valueBefore = _reportedUsd6();

        _exitBridge(amount);
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, 0);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, HYPE_START);
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the credit never arrived");
        IHyperCoreHypeBridgeAdapter.TransferState memory state = adapter.getTransfer();
        assertEq(uint8(state.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit), "waiting");

        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        adapter.finalize();
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector,
                uint256(state.startedAt) + QUIET_PASS
            )
        );
        adapter.abandon();

        // the window times out; the stored value (S - A) is below the live one (S) by less than the threshold
        _passTransferTimeout();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_reportedUsd6(), valueBefore, "the refresh restored the live value: nothing left the vault");

        // a new transfer is refused while the adapter is busy
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
                address(adapter)
            )
        );
        _exitBridge(amount);

        vm.warp(block.timestamp + QUIET_PASS);
        CoreSimulatorLib.nextBlock();
        vm.expectEmit(false, false, false, true, address(adapter));
        emit IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterTransferAbandoned(
            IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
            amount
        );
        adapter.abandon();
        assertEq(uint8(adapter.getTransfer().phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "abandoned");
        assertTrue(adapter.isIdle(), "free");

        // the next transfer runs to the end
        _refreshMarkets();
        _exitBridge(amount);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        _settleWindow();
        assertEq(_vaultWhypeWei(), WHYPE_START + amountEvm, "the vault received the WHYPE");
        assertEq(_hypeWei(), HYPE_START - amount, "the vault paid the HYPE once");
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertTrue(adapter.isIdle(), "free after the second transfer");
    }

    // ------------------------------------------------------------------
    // closing while the vault is paused
    // ------------------------------------------------------------------

    /// @dev The guardian closes the vault in the middle of a transfer. The operator can still close the transfer (the
    ///      adapter asks for the role that guards `execute`, not for `canCall`, which a closed vault refuses). After
    ///      the vault is opened again the refresh settles the record and the value is right.
    function testClosingStepWorksWhileTheVaultIsPausedAndTheValueIsRightAfterUnpause() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        uint256 valueBefore = _reportedUsd6();
        vm.prank(_owner);
        _accessManager.grantRole(Roles.GUARDIAN_ROLE, _guardian, 0);

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();

        vm.prank(_guardian);
        _accessManager.updateTargetClosed(address(_vault), true);
        (bool canCall, ) = _accessManager.canCall(address(this), address(_vault), _vault.execute.selector);
        assertFalse(canCall, "the vault is closed: canCall refuses the operator");

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the WHYPE reached the vault in the pause");
        assertTrue(_isPending(), "the record is still open: nothing could refresh it");
        assertEq(_reportedUsd6(), valueBefore - _hypeUsd6(ROUTE_CORE_WEI), "the stored value is still lowered");

        vm.prank(_guardian);
        _accessManager.updateTargetClosed(address(_vault), false);
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer, right after the pause is lifted");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free");
    }

    // ------------------------------------------------------------------
    // the record follows the adapter's delivery, not WHYPE moving in and out of the vault
    // ------------------------------------------------------------------

    /// @dev The record of a transfer toward HyperEVM is bound to the adapter's delivery counter, not to the WHYPE
    ///      balance of the vault. WHYPE that leaves the vault in the same batch (a deposit into a lending market)
    ///      neither delays the settlement to the timeout nor settles it early: the delivery alone closes the record.
    function testWhypeOutflowInTheWindowDoesNotDelayTheSettlementPastTheDelivery() public {
        HyperCoreHypeBridgeWindowWhypeOutflowFuse outflowFuse = new HyperCoreHypeBridgeWindowWhypeOutflowFuse(
            UNDERLYING_MARKET_ID,
            address(_whype),
            _sink
        );
        address[] memory fuses = new address[](1);
        fuses[0] = address(outflowFuse);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);

        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        uint256 valueBefore = _reportedUsd6();
        uint256 outflow = 1e18;

        // one batch: the bridge-out opens the record, then 1 WHYPE leaves the vault
        FuseAction[] memory batch = new FuseAction[](2);
        batch[0] = _bridgeAction(
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.exit.selector,
                HyperCoreHypeBridgeFuseExitData({amountWei: ROUTE_CORE_WEI})
            )
        )[0];
        batch[1] = FuseAction(
            address(outflowFuse),
            abi.encodeCall(HyperCoreHypeBridgeWindowWhypeOutflowFuse.enter, (outflow))
        );
        _vault.execute(batch);
        assertEq(_whype.balanceOf(_sink), outflow, "the WHYPE left the vault");
        CoreSimulatorLib.nextBlock();

        // before the delivery the record stays open although the time gate has passed
        assertEq(_deliveredWei(), 0, "nothing delivered yet");
        _passWindowAndCoreBlock();
        _expectRefreshRefused();

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START - outflow + ROUTE_EVM_WEI, "the delivery arrived");
        assertEq(_deliveredWei(), ROUTE_EVM_WEI, "the delivery is counted whatever left the vault");

        // the delivery closes the record: the timeout is not needed
        _expectRefreshSettles();
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_reportedUsd6(), valueBefore - (outflow * MARK_USD) / 1e12, "only the WHYPE that left is missing");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free");
    }

    /// @dev WHYPE donated to the vault inside the window does not open the gate: the record is bound to the adapter's
    ///      delivery counter, so even a donation equal to the amount of the transfer leaves it open until the delivery.
    ///      The donated WHYPE is real and is counted in the value once the record closes.
    function testWhypeDonationInTheWindowDoesNotOpenTheGateBeforeTheDelivery() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        uint256 valueBefore = _reportedUsd6();

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + ROUTE_CORE_WEI, "the HYPE is at the adapter");

        // the donation equals the amount of the transfer
        _seedWhype(ROUTE_EVM_WEI);
        _passWindowAndCoreBlock();
        assertEq(_deliveredWei(), 0, "the donation is not a delivery");
        _expectRefreshRefused();
        assertTrue(_isPending(), "the gate stays shut before the HYPE is delivered");
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit),
            "not closed yet"
        );
        assertEq(_adapterNativeWei(), 0, "nothing delivered yet");

        // the delivery closes the record and the donated WHYPE is counted too
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        _expectRefreshSettles();
        assertEq(_vaultWhypeWei(), WHYPE_START + 2 * ROUTE_EVM_WEI, "donation plus delivery");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
        assertEq(_reportedUsd6(), valueBefore + _evmUsd6(ROUTE_EVM_WEI), "the value before plus the donation");
    }

    /// @dev The same batch that opens the record of a transfer toward HyperEVM also withdraws the amount of the
    ///      transfer in WHYPE from a lending market the vault already counts. The record is bound to the adapter's
    ///      delivery counter, so that own inflow does not settle it: after the window and a later Core block it stays
    ///      open and every user flow is refused. Only the delivery settles it, and then a deposit is priced on the true
    ///      value, not on the value lowered by the HYPE in transit.
    function testOwnWhypeInflowInTheSameBatchDoesNotSettleTheRecordBeforeTheDelivery() public {
        _openWindowWithOwnWhypeInflow();
        _passWindowAndCoreBlock();
        assertEq(_deliveredWei(), 0, "the own inflow is not a delivery");
        _expectRefreshRefused();
        assertTrue(_isPending(), "the record is still open although nothing was delivered");
        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()));
        _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();
        assertEq(
            uint8(_adapterPhase()),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit),
            "the adapter still waits for the credit"
        );
        assertEq(_adapterNativeWei(), 0, "no HYPE was delivered");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + INFLOW_CORE_WEI, "the HYPE sits on the adapter");

        // the operator closes the transfer: only now the record settles
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + 2 * INFLOW_EVM_WEI, "the delivery arrived on top of the inflow");
        _expectRefreshSettles();
        uint256 nav = _vault.totalAssets();
        assertEq(
            nav,
            _usdc.balanceOf(address(_vault)) + _expectedReportedUsd6() + _evmUsd6(ERC4626_SUPPLY_WEI - INFLOW_EVM_WEI),
            "the value is the balances: no HYPE is in transit any more"
        );

        // a deposit is priced on the true value
        uint256 supply = _vault.totalSupply();
        uint256 shares = _userDeposit(1_000e6);
        assertEq(shares, _sharesFor(1_000e6, supply, nav), "shares priced on the true value");
        assertEq(_vault.totalAssets(), nav + 1_000e6, "the deposit is added to the true value");
    }

    /// @dev Characterization of a known limitation, not a defect fix: `execute` stores the value minus the HYPE in
    ///      transit and then accrues the performance fee in the same call. With a non-zero update interval that has
    ///      passed, the high-water mark is lowered to the share rate of that lowered value, so when the transfer
    ///      closes the return of the HYPE sits above the lowered mark and is charged as profit.
    function testPinnedBridgeOutLowersTheHighWaterMarkAndTheReturnIsChargedAsProfit() public {
        _configurePerformanceFee();
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        vm.warp(block.timestamp + 1 hours + 1);
        uint256 hwmBefore = _hwm();
        assertGt(hwmBefore, 0, "the mark is set");
        uint256 navBefore = _vault.totalAssets();
        uint256 supply = _vault.totalSupply();
        uint256 transitUsd6 = _hypeUsd6(ROUTE_CORE_WEI);
        uint256 feeSharesBefore = _vault.balanceOf(_feeAccount);

        _exitBridge(ROUTE_CORE_WEI);

        uint256 loweredRate = Math.mulDiv(ONE_SHARE * HWM_SCALE, navBefore - transitUsd6 + 1, supply + SHARE_SCALE);
        assertLt(loweredRate, hwmBefore, "the stored value is lower");
        assertEq(_hwm(), loweredRate, "the mark follows the rate of the lowered value");
        assertEq(_vault.balanceOf(_feeAccount), feeSharesBefore, "no fee in the window");

        // the transfer closes and the value returns
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        _settleWindow();
        assertEq(_vault.totalAssets(), navBefore, "the value before the transfer is back");

        // the first accrual after the settlement mints shares worth the fee share of the returned HYPE
        uint256 feeShares = _vault.balanceOf(_feeAccount) - feeSharesBefore;
        assertGt(feeShares, 0, "the return of the HYPE was charged as profit");
        assertApproxEqRel(
            _vault.convertToAssets(feeShares),
            (transitUsd6 * PERFORMANCE_FEE) / 10_000,
            1e15,
            "fee shares are worth the fee percentage of the HYPE that only returned"
        );
    }

    // ------------------------------------------------------------------
    // the record is bound to the adapter: what does and does not settle it
    // ------------------------------------------------------------------

    /// @dev A HYPE credit on the vault's HyperCore account from another source (a late fill, a transfer from another
    ///      account) does not settle the record of a transfer toward HyperCore, even when it equals the amount of the
    ///      transfer. The adapter's forward settles it.
    function testUnrelatedHypeCreditOnTheVaultCoreAccountDoesNotSettleAnEnterRecord() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        uint64 amountCore = 2e8;

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();

        // the credit equals the amount of the transfer and lands before the adapter forwards anything
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, HYPE_START + amountCore);
        _passWindowAndCoreBlock();
        assertEq(_hypeWei(), HYPE_START + amountCore, "the unrelated credit is on the vault's Core account");
        assertEq(_deliveredWei(), 0, "the credit is not a delivery of the adapter");
        _expectRefreshRefused();
        assertTrue(_isPending(), "the record stays open");

        // the forward of the adapter settles it
        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault),
            "one call forwards"
        );
        CoreSimulatorLib.nextBlock();
        assertEq(_deliveredWei(), 2e18, "the debit of the forward is visible: the delivery is counted");
        _expectRefreshSettles();
        assertEq(_hypeWei(), HYPE_START + 2 * amountCore, "the credit and the forward");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Neither sweep of the adapter settles an open record. The adapter is freed by the quiet-delay abandon
    ///      while the record is still open (its timeout is raised above the quiet delay); a sweep of native HYPE to
    ///      the vault as WHYPE, equal to the amount of the transfer, and a sweep of HyperCore HYPE to the vault leave
    ///      the delivery counter at zero, so the record stays open until its timeout.
    function testSweepsDoNotSettleAnOpenRecord() public {
        _grantExtraConfig(HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds, uint240(2 * QUIET_PASS));
        _allowRejectedActions();
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        uint64 amount = 10e8;
        uint256 amountEvm = 10e18;

        // the credit never arrives (the vault has no HYPE at the block of the action), so the adapter waits
        _exitBridge(amount);
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, 0);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, HYPE_START);
        vm.warp(block.timestamp + QUIET_PASS);
        CoreSimulatorLib.nextBlock();
        adapter.abandon();
        assertTrue(adapter.isIdle(), "the adapter is free");
        assertTrue(_isPending(), "the record is still open");
        assertEq(_deliveredWei(), 0, "no delivery");

        // sweep of native HYPE, as much as the transfer would have delivered
        vm.deal(address(adapter), amountEvm);
        uint256 whypeBefore = _vaultWhypeWei();
        adapter.sweepToVault();
        assertEq(_vaultWhypeWei(), whypeBefore + amountEvm, "the WHYPE reached the vault");
        _passWindowAndCoreBlock();
        assertEq(_deliveredWei(), 0, "a sweep is not a delivery");
        assertEq(_deliveredStored(), 0, "the stored counter is untouched");
        _expectRefreshRefused();

        // sweep of HyperCore HYPE to the vault
        uint64 sweepAmount = 5e7;
        uint256 hypeBefore = _hypeWei();
        adapter.sweepCoreToVault(sweepAmount);
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), hypeBefore + sweepAmount, "the HYPE reached the vault's Core account");
        assertEq(_deliveredWei(), 0, "a Core sweep is not a delivery");
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.None), "the sweep is recorded");
        assertEq(_deliveredStored(), 0, "the stored counter is untouched");
        _passWindowAndCoreBlock();
        _expectRefreshRefused();

        // only the timeout closes the record
        vm.warp(block.timestamp + 2 * QUIET_PASS);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Masking donation without a resubmission. After the debit of the forward is visible, the view of the
    ///      adapter already shows the delivery but it is not stored yet. A HYPE donation to the adapter's Core account
    ///      of at least the amount hides that debit, so the delivery disappears from the view and the record stays
    ///      open until the timeout. The donor pays at least the amount, which reaches nobody but the adapter.
    function testMaskingDonationBeforeTheDeliveryIsStoredKeepsTheRecordOpenUntilTheTimeout() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward");
        CoreSimulatorLib.nextBlock();
        assertEq(_deliveredWei(), 2e18, "the debit is visible: the view shows the delivery");
        assertEq(_deliveredStored(), 0, "it is not stored yet");

        CoreSimulatorLib.forceSpotBalance(_adapter(), HYPE_TOKEN, uint64(_adapterCoreWei() + 2e8));
        assertEq(_deliveredWei(), 0, "the donation hides the debit");
        _passWindowAndCoreBlock();
        _expectRefreshRefused();

        _passTransferTimeout();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Masking donation after the protecting call. With no resubmission, one extra `finalize()` once the debit
    ///      is visible stores the delivery for good: a later donation to the adapter's Core account cannot take it
    ///      back and the record settles.
    function testExtraFinalizeBeforeTheDonationStoresTheDeliveryWithoutAResubmission() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward");
        CoreSimulatorLib.nextBlock();

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.None), "the extra call stores it");
        assertEq(_deliveredStored(), 2e18, "stored for good");
        assertTrue(IHyperCoreHypeBridgeAdapter(_adapter()).isIdle(), "the adapter is free");

        CoreSimulatorLib.forceSpotBalance(_adapter(), HYPE_TOKEN, uint64(_adapterCoreWei() + 2e8));
        assertEq(_deliveredWei(), 2e18, "the donation cannot take it back");
        _expectRefreshSettles();
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Masking donation in the quiet period after a resubmission. The forward was dropped and resubmitted; once
    ///      its debit is visible the view shows the delivery but `finalize()` is refused until the quiet delay has
    ///      passed, so the extra call cannot protect it. A donation before the record is latched hides the debit again
    ///      and the record stays open until its timeout.
    function testMaskingDonationInTheQuietPeriodAfterAResubmissionKeepsTheRecordOpen() public {
        IHyperCoreHypeBridgeAdapter adapter = _startResubmittedForward();

        assertEq(_deliveredWei(), 2e18, "the debit of the resubmission is visible: the view shows the delivery");
        assertEq(_deliveredStored(), 0, "it is not stored");
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted));
        adapter.finalize();

        // the donation before the record is latched
        CoreSimulatorLib.forceSpotBalance(_adapter(), HYPE_TOKEN, uint64(_adapterCoreWei() + 2e8));
        assertEq(_deliveredWei(), 0, "the donation hides the debit");
        _expectRefreshRefused();

        _passTransferTimeout();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settled the record");
        assertEq(_reportedUsd6(), _expectedReportedUsd6(), "equals the balances");
    }

    /// @dev Latching through the vault in the quiet period. After a resubmission and a visible debit, an authorized
    ///      refresh of the vault settles the record from the view although `finalize()` is refused, and user flows
    ///      pass. A donation to the adapter's Core account after that cannot reopen the record, but it hides the debit,
    ///      so the transit gate closes the user flows until the operator resubmits (the donation then goes to the
    ///      vault). The adapter stays busy until the quiet delay has passed, as before.
    function testAuthorizedRefreshInTheQuietPeriodLatchesTheRecordAndALaterDonationClosesOnlyTheTransitGate() public {
        IHyperCoreHypeBridgeAdapter adapter = _startResubmittedForward();
        assertEq(_deliveredWei(), 2e18, "the view shows the delivery");

        // the refresh by the vault latches the record
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCorePendingLib.HyperCoreActionSettled(_nonce());
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the record is latched");

        uint256 nav = _vault.totalAssets();
        uint256 supply = _vault.totalSupply();
        assertEq(_userDeposit(1_000e6), _sharesFor(1_000e6, supply, nav), "a user flow passes");

        // a later donation does not reopen the record, but the adapter's balance shows the amount again
        CoreSimulatorLib.forceSpotBalance(_adapter(), HYPE_TOKEN, uint64(_adapterCoreWei() + 2e8));
        assertEq(_deliveredWei(), 0, "the view lost the delivery");
        assertFalse(_isPending(), "the record stays settled");
        assertTrue(adapter.isTransferInTransit(), "the donation hides the debit");
        _expectUserDepositRefusedInTransit(1_000e6);

        // the operator's resubmission sends the donated HYPE to the vault and the flows pass again
        vm.warp(block.timestamp + RETRY_PASS);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit), "resubmitted");
        CoreSimulatorLib.nextBlock();
        assertFalse(adapter.isTransferInTransit(), "the debit is visible again");
        nav = _refreshAndTotalAssets();
        supply = _vault.totalSupply();
        assertEq(_userDeposit(1_000e6), _sharesFor(1_000e6, supply, nav), "a user flow passes again");

        // the adapter stays busy for the whole quiet period
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
                address(adapter)
            )
        );
        _enterBridge(1e18);
    }

    /// @dev A transfer toward HyperEVM whose delivery is lost: the debit is visible, the native HYPE never arrives and
    ///      the adapter waits. Anyone can send the missing native HYPE to the adapter; one operator `finalize()` then
    ///      pays the vault exactly the amount and frees the adapter. A delivery that arrives late is surplus that
    ///      `sweepToVault()` returns to the vault.
    function testLostDeliveryIsUnblockedByANativeTopUpFromAnyone() public {
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        uint256 valueBefore = _reportedUsd6();

        _exitBridge(ROUTE_CORE_WEI);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out");
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterNativeWei(), ROUTE_EVM_WEI, "the delivery arrived");
        // the delivery is lost: the debit stays visible, the native HYPE is gone
        vm.deal(address(adapter), 0);
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the debit is visible: only the reserve is left");
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait), "nothing to do");
        vm.expectRevert(_nothingToDo(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted));
        adapter.finalize();

        // a third party sends the missing native HYPE
        address topUp = makeAddr("NATIVE_TOP_UP");
        vm.deal(topUp, ROUTE_EVM_WEI);
        vm.prank(topUp);
        (bool sent, ) = address(adapter).call{value: ROUTE_EVM_WEI}("");
        assertTrue(sent, "the adapter accepts native HYPE from anyone");
        assertEq(uint8(adapter.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "pays now");

        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap and pay");
        assertEq(_vaultWhypeWei(), WHYPE_START + ROUTE_EVM_WEI, "the vault received exactly the amount");
        assertEq(_adapterNativeWei(), 0, "nothing left on the adapter");
        assertEq(_adapterWhypeWei(), 0, "nothing wrapped and left");
        assertTrue(adapter.isIdle(), "the adapter is free");
        _settleWindow();
        assertEq(_reportedUsd6(), valueBefore, "the value before the transfer");

        // a late delivery is surplus: the operator sweeps it to the vault
        vm.deal(address(adapter), ROUTE_EVM_WEI);
        adapter.sweepToVault();
        assertEq(_vaultWhypeWei(), WHYPE_START + 2 * ROUTE_EVM_WEI, "the late delivery went to the vault");
        assertEq(_adapterNativeWei(), 0, "the adapter holds nothing");
    }

    // ------------------------------------------------------------------
    // helpers

    // ---- fixtures of the ERC4626 and fee tests ----

    uint256 internal constant ERC4626_SUPPLY_WEI = 15e18;
    uint256 internal constant INFLOW_CORE_WEI = 10e8;
    uint256 internal constant INFLOW_EVM_WEI = 10e18;
    uint256 internal constant PERFORMANCE_FEE = 2_000;
    uint256 internal constant ONE_SHARE = 1e8;
    uint256 internal constant SHARE_SCALE = 100;
    uint256 internal constant HWM_SCALE = 1e12;

    MockERC4626 internal _lendingMarket;
    Erc4626SupplyFuse internal _lendingFuse;
    FeeManager internal _feeManager;
    address internal _feeAccount;

    /// @dev Adds an ERC4626 market that holds WHYPE (a stand-in for a lending market) and supplies
    ///      `ERC4626_SUPPLY_WEI` of the vault's WHYPE to it, so the vault counts it in that market.
    function _addLendingMarketAndSupply() internal {
        _lendingMarket = new MockERC4626(IERC20(address(_whype)), "Lending WHYPE", "lWHYPE");
        _lendingFuse = new Erc4626SupplyFuse(IporFusionMarkets.ERC4626_0001);
        Erc4626BalanceFuse lendingBalanceFuse = new Erc4626BalanceFuse(IporFusionMarkets.ERC4626_0001);
        address[] memory fuses = new address[](1);
        fuses[0] = address(_lendingFuse);
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = bytes32(uint256(uint160(address(_lendingMarket))));
        vm.startPrank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);
        PlasmaVaultGovernance(address(_vault)).addBalanceFuse(
            IporFusionMarkets.ERC4626_0001,
            address(lendingBalanceFuse)
        );
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(IporFusionMarkets.ERC4626_0001, substrates);
        vm.stopPrank();

        _vault.execute(
            _one(
                address(_lendingFuse),
                abi.encodeWithSelector(
                    Erc4626SupplyFuse.enter.selector,
                    Erc4626SupplyFuseEnterData({
                        vault: address(_lendingMarket),
                        vaultAssetAmount: ERC4626_SUPPLY_WEI,
                        minSharesOut: 0
                    })
                )
            )
        );
        uint256[] memory marketIds = new uint256[](3);
        marketIds[0] = MARKET_ID;
        marketIds[1] = UNDERLYING_MARKET_ID;
        marketIds[2] = IporFusionMarkets.ERC4626_0001;
        vm.prank(_atomist);
        _vault.updateMarketsBalances(marketIds);
    }

    /// @dev One batch: the bridge-out of `INFLOW_CORE_WEI` opens the record, then the vault withdraws the same
    ///      amount of WHYPE from the lending market it already counts. Returns the end of the window.
    function _openWindowWithOwnWhypeInflow() internal returns (uint256 until) {
        _seedWhype(WHYPE_START + ERC4626_SUPPLY_WEI);
        _giveCoreHype(HYPE_START);
        _addLendingMarketAndSupply();

        FuseAction[] memory batch = new FuseAction[](2);
        batch[0] = _bridgeAction(
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.exit.selector,
                HyperCoreHypeBridgeFuseExitData({amountWei: uint64(INFLOW_CORE_WEI)})
            )
        )[0];
        batch[1] = FuseAction(
            address(_lendingFuse),
            abi.encodeWithSelector(
                Erc4626SupplyFuse.exit.selector,
                Erc4626SupplyFuseExitData({
                    vault: address(_lendingMarket),
                    vaultAssetAmount: INFLOW_EVM_WEI,
                    maxSharesBurned: type(uint256).max,
                    minAssetsOut: 0
                })
            )
        );
        _vault.execute(batch);
        assertEq(_vaultWhypeWei(), WHYPE_START + INFLOW_EVM_WEI, "the vault took its own WHYPE out of the market");
        until = _pendingUntil();
    }

    function _passWindowAndCoreBlock() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
    }

    function _configurePerformanceFee() internal {
        _feeAccount = PlasmaVaultGovernance(address(_vault)).getPerformanceFeeData().feeAccount;
        _feeManager = FeeManager(FeeAccount(_feeAccount).FEE_MANAGER());
        RecipientFee[] memory recipientFees = new RecipientFee[](1);
        recipientFees[0] = RecipientFee({recipient: makeAddr("FEE_RECIPIENT"), feeValue: PERFORMANCE_FEE});
        vm.prank(_atomist);
        _feeManager.updatePerformanceFee(recipientFees);
        vm.prank(_owner);
        _feeManager.updateIntervalHighWaterMarkPerformanceFee(uint32(1 hours));
    }

    function _hwm() internal view returns (uint256) {
        return _feeManager.getPlasmaVaultHighWaterMarkPerformanceFee().highWaterMark;
    }

    // ------------------------------------------------------------------

    /// @dev Toward HyperEVM with a fee above the reserve: the vault sends `amount_` to the adapter, the operator
    ///      bridges out and HyperCore drops the action. Returns the adapter in the phase `ToEvmSubmitted`.
    function _startRejectedBridgeOut(
        uint64 fee_,
        uint64 amount_
    ) internal returns (IHyperCoreHypeBridgeAdapter adapter) {
        _allowRejectedActions();
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        adapter = IHyperCoreHypeBridgeAdapter(_adapter());
        assertGt(fee_, ADAPTER_RESERVE_WEI, "the fee exceeds the reserve");
        _hyperCore.setHypeBridgeOutFee(fee_);

        _exitBridge(amount_);
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount_, "the vault's HYPE reached the adapter");
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge out sent");
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount_, "the action was dropped: no debit");
        assertEq(_adapterNativeWei(), 0, "the action was dropped: nothing delivered");
        assertEq(
            uint8(adapter.getTransfer().phase),
            uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted),
            "the adapter cannot tell: it still waits"
        );
    }

    /// @dev Passes the retry delay, resubmits through `finalize()` and runs the Core block. `expectedAmount_` is the
    ///      amount of the new action.
    function _resubmit(IHyperCoreHypeBridgeAdapter adapter_, uint64 expectedAmount_) internal {
        vm.warp(block.timestamp + RETRY_PASS);
        CoreSimulatorLib.nextBlock();
        assertEq(uint8(adapter_.nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit), "resubmission allowed");
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.Resubmit), "resubmitted");
        IHyperCoreHypeBridgeAdapter.TransferState memory state = adapter_.getTransfer();
        assertEq(state.lastSubmittedAmount, expectedAmount_, "the amount of the resubmission");
        assertTrue(state.resubmitted, "marked as resubmitted");
        CoreSimulatorLib.nextBlock();
    }

    /// @dev Toward HyperCore: the forward of the adapter is dropped by HyperCore, resubmitted, and the debit of the
    ///      resubmission is visible. The record is open and the adapter is in the quiet period (10 s after the
    ///      resubmission, 3600 s needed). Returns the adapter.
    function _startResubmittedForward() internal returns (IHyperCoreHypeBridgeAdapter adapter) {
        _allowRejectedActions();
        _seedWhype(WHYPE_START);
        _giveCoreHype(HYPE_START);
        adapter = IHyperCoreHypeBridgeAdapter(_adapter());

        _enterBridge(2e18);
        CoreSimulatorLib.nextBlock();
        uint256 adapterCore = _adapterCoreWei();
        assertEq(uint8(_finalizeAdapter()), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward sent");
        // the action is dropped: the adapter has no HYPE at the block
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, 0);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.forceSpotBalance(address(adapter), HYPE_TOKEN, uint64(adapterCore));
        assertEq(_hypeWei(), HYPE_START, "the forward was dropped: the vault received nothing");

        _resubmit(adapter, 2e8);
        assertEq(_hypeWei(), HYPE_START + 2e8, "the resubmission reached the vault");
    }

    function _allowRejectedActions() internal {
        CoreSimulatorLib.setRevertOnFailure(false);
    }

    /// @dev Passes the default transfer timeout and a Core block (no settlement assertion).
    function _passTransferTimeout() internal {
        vm.warp(block.timestamp + TIMEOUT_PASS);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
    }

    /// @dev Adds one `Config` substrate to the current list of market 55 (`grantMarketSubstrates` replaces the list).
    function _grantExtraConfig(HyperCoreSubstrateLib.ConfigKey key_, uint240 value_) internal {
        bytes32[] memory current = PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID);
        bytes32[] memory extended = new bytes32[](current.length + 1);
        for (uint256 i; i < current.length; ++i) {
            extended[i] = current[i];
        }
        extended[current.length] = HyperCoreSubstrateLib.encodeConfig(key_, value_);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, extended);
    }

    function _navJumpError(uint256 storedUsd6_, uint256 liveUsd6_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreValuationLib.HyperCoreNavJumpExceeded.selector,
                storedUsd6_ * 1e12,
                liveUsd6_ * 1e12,
                uint256(5_000)
            );
    }

    function _nothingToDo(IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector, phase_);
    }

    function _notAllowed(uint256 index_, address fuse_, bytes4 selector_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                index_,
                fuse_,
                selector_
            );
    }

    function _recordHash() internal view returns (bytes32) {
        bytes memory words;
        for (uint256 i; i < RECORD_WORDS; ++i) {
            words = abi.encodePacked(words, vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + i)));
        }
        return keccak256(words);
    }

    /// @dev Nonce of the open record, read from the vault storage.
    function _nonce() internal view returns (uint256) {
        return uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + NONCE_SLOT_OFFSET)));
    }

    function _szi() internal view returns (int64) {
        return HyperCoreLib.position(address(_vault), HYPE_PERP).szi;
    }

    /// @dev ERC-4626 conversion with the vault's decimals offset, floor rounding.
    function _sharesFor(uint256 assets_, uint256 supply_, uint256 nav_) internal view returns (uint256) {
        uint256 offset = uint256(_vault.decimals()) - uint256(_usdc.decimals());
        return (assets_ * (supply_ + 10 ** offset)) / (nav_ + 1);
    }

    function _one(address fuse_, bytes memory data_) internal pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, data_);
    }

    function _depositActions(uint256 amount_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_depositFuse),
                abi.encodeWithSelector(
                    HyperCoreDepositFuse.enter.selector,
                    HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: amount_})
                )
            );
    }

    function _marginActions(uint256 usd6_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_marginFuse),
                abi.encodeWithSelector(
                    HyperCoreMarginFuse.enter.selector,
                    // forge-lint: disable-next-line(unsafe-typecast)
                    HyperCoreMarginFuseEnterData({usd6: uint64(usd6_), toPerp: true})
                )
            );
    }

    function _sendActions() internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_sendFuse),
                abi.encodeWithSelector(
                    HyperCoreSendFuse.enterSendAsset.selector,
                    HyperCoreSendFuseSendAssetData({
                        destination: address(_vault),
                        sourceDex: 0,
                        destinationDex: 0,
                        tokenIndex: USDC_TOKEN,
                        amountWei: 1e8
                    })
                )
            );
    }

    function _perpOrder(
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_orderFuse),
                abi.encodeWithSelector(
                    HyperCoreOrderFuse.enter.selector,
                    HyperCoreOrderFuseEnterData({
                        asset: HYPE_PERP,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        reduceOnly: reduceOnly_,
                        tif: HyperCoreLib.TIF_IOC,
                        cloid: cloid_
                    })
                )
            );
    }
}
