// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreSpotFlowTestBase} from "./HyperCoreSpotFlowTestBase.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @notice IL-9771: pins two KNOWN LIMITATIONS of the spot order fuse (documented in the README). The tests assert
///         the current, accepted behaviour with exact numbers; they are NOT a statement that the behaviour is desired.
///         No settlement mechanism is added for either case; the mitigation stays operational (the bot confirms the
///         fill before it sends the next order).
/// @dev The Core queue is held by NOT calling `CoreSimulatorLib.nextBlock()` between steps: time and the block number
///      are moved by hand (`vm.warp`, `vm.roll`), so a CoreWriter order sent by the vault stays unexecuted on Core
///      while its pending window passes and the record is released by timing alone
///      (`HyperCorePendingLib.isActionSettled`, no observation of the fill). `nextBlock()` later delivers the queue.
contract HyperCoreSpotOrderLateFillPinTest is HyperCoreSpotFlowTestBase {
    uint256 internal constant CORE_FUNDING = 20_000e6;
    /// @dev 100.5 HYPE in the 1e8 order scale.
    uint64 internal constant BUY_SZ = 100_5e7;
    uint64 internal constant BUY_LIMIT = 40_10e6;
    uint64 internal constant SELL_LIMIT = 39_90e6;
    /// @dev USDC (6 decimals) deposited to Core while the sell is still queued.
    uint256 internal constant LATE_DEPOSIT_USD6 = 1_000e6;

    /// @dev One order = 249.37 HYPE (lot 0.01). At the 40 USDC reference it is worth 9,974.8 USDC, so a single order
    ///      fits the granted `SpotBalanceCap` of 10,000 USDC and two orders on a visible balance do not. At the
    ///      limit 40.10 its notional (9,999.737 USDC) is below `MAX_NOTIONAL_USD6` (10,000 USDC).
    uint64 internal constant CAP_ORDER_SZ = 24_937e6;
    uint256 internal constant CAP_FUNDING = 40_000e6;
    /// @dev HYPE wei (8 decimals) credited by one executed order: 24,937e6 minus the 7 bps fee (17,455,900).
    uint256 internal constant NET_ONE_ORDER_WEI = 24_919_544_100;

    // ------------------------------------------------------------------
    // known limitation 1: a fill after the window settles a later deposit early
    // ------------------------------------------------------------------

    /// @notice KNOWN LIMITATION (pinned, not desired): a sell that fills after its window raises the Core USDC balance
    ///         and satisfies the balance effect of a LATER deposit before that deposit is credited. The deposit record
    ///         is released early and the stored market value excludes the amount still in flight until it lands.
    /// @dev The simulator credits a wallet deposit at once, so the Core lag is modelled with `forceSpotBalance`: right
    ///      after the deposit the credit is taken back (Core has not credited it yet), and put back at the end.
    ///      Sequence: sell queued (held) -> window passes, record released by timing -> deposit of 1,000 USDC with
    ///      the credit lagging -> window passes, the refresh is still refused (effect not observed) -> the late sell
    ///      fills, USDC rises by the sell proceeds (more than the deposit) -> the refresh succeeds and the value is
    ///      lower than the true value by exactly the deposit -> the credit lands, the value rises by the deposit.
    function testKnownLimitationSellFilledAfterWindowSettlesLaterDepositEarly() public {
        _coreDeposit(CORE_FUNDING);
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        _settleWindow();

        uint64 sellSz = uint64((_hypeWei() / HYPE_LOT) * HYPE_LOT);
        assertEq(sellSz, 100_42e6, "100.42 HYPE sold");
        uint256 hypeBeforeSell = _hypeWei();
        uint256 usdcBeforeSell = _usdcWei();

        // the sell is queued on Core and not executed (no nextBlock); the window passes and the record is released
        _vault.execute(_spotOrder(false, SELL_LIMIT, sellSz, _nextCloid++));
        assertEq(_hypeWei(), hypeBeforeSell, "sell not executed yet: HYPE");
        assertEq(_usdcWei(), usdcBeforeSell, "sell not executed yet: USDC");
        _passWindowWithoutCoreBlock();
        assertEq(
            _marketValueUsd6(),
            _expectedValueUsd6(),
            "value before the fill: the full HYPE at the mark, the sale not yet visible"
        );

        // a later deposit whose credit lags on Core
        _vault.execute(_depositAction(LATE_DEPOSIT_USD6));
        assertEq(_usdcWei(), usdcBeforeSell + LATE_DEPOSIT_USD6 * 100, "simulator credits the wallet deposit at once");
        CoreSimulatorLib.forceSpotBalance(address(_vault), USDC_TOKEN, uint64(usdcBeforeSell));
        assertEq(_usdcWei(), usdcBeforeSell, "model: Core has not credited the deposit yet");
        assertTrue(_isPending(), "the deposit opens a record");

        // window passed, sell still queued, credit not observed: the record stays and the refresh is refused
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        _expectRefreshRefused();
        assertTrue(_isPending(), "record of the deposit is still open before the late fill");

        // the late sell fills: USDC rises by the proceeds, which exceed the deposit still in flight
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), hypeBeforeSell - sellSz, "late fill: HYPE debited");
        assertEq(_usdcWei(), usdcBeforeSell + _sellNetUsdcWei(sellSz), "late fill: USDC credited net of the fee");
        assertGt(_sellNetUsdcWei(sellSz), LATE_DEPOSIT_USD6 * 100, "the proceeds exceed the deposit amount");

        // the record is released by the sale, not by the deposit: the refresh now succeeds
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "deposit record released early by the sell fill");
        uint256 valueWhileInFlight = _marketValueUsd6();
        assertEq(valueWhileInFlight, _expectedValueUsd6(), "stored value equals the balances visible on Core");

        // the credit lands: the value rises by exactly the amount that was in flight
        CoreSimulatorLib.forceSpotBalance(address(_vault), USDC_TOKEN, uint64(_usdcWei() + LATE_DEPOSIT_USD6 * 100));
        _refreshAndTotalAssets();
        uint256 valueAfterCredit = _marketValueUsd6();
        assertEq(valueAfterCredit, _expectedValueUsd6(), "value after the credit equals the balances");
        assertEq(
            valueAfterCredit - valueWhileInFlight,
            LATE_DEPOSIT_USD6,
            "value was understated by the amount in flight"
        );
    }

    // ------------------------------------------------------------------
    // known limitation 2: delayed buys overshoot the balance cap
    // ------------------------------------------------------------------

    /// @notice Control for the pin below: when the earlier fill IS visible on Core, the cap works and the second buy
    ///         of the same size is refused with the full data (value of balance + order, rounded up, and the cap).
    function testKnownLimitationControlVisibleFillStopsSecondBuyAtCap() public {
        _coreDeposit(CAP_FUNDING);
        _sendSpotOrder(true, BUY_LIMIT, CAP_ORDER_SZ);
        _settleWindow();
        assertEq(_hypeWei(), NET_ONE_ORDER_WEI, "first fill visible");

        uint256 balanceAfterWei = NET_ONE_ORDER_WEI + CAP_ORDER_SZ;
        assertEq(balanceAfterWei, 49_856_544_100, "balance plus the second order, wei");
        uint256 valueUsd6 = _capValueUsd6(balanceAfterWei);
        assertEq(valueUsd6, 19_942_617_640, "value counted by the cap check, USD 6 decimals");
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapExceeded.selector,
                HYPE_TOKEN,
                valueUsd6,
                BALANCE_CAP_USD6
            )
        );
        _vault.execute(_spotOrder(true, BUY_LIMIT, CAP_ORDER_SZ, _nextCloid++));
    }

    /// @notice KNOWN LIMITATION (pinned, not desired): one buy sent and filled stays within the cap (no overshoot).
    function testKnownLimitationOneDelayedBuyStaysWithinCap() public {
        _coreDeposit(CAP_FUNDING);
        _sendHeldBuys(1);
        CoreSimulatorLib.nextBlock();
        _settleWindow();

        assertEq(_hypeWei(), NET_ONE_ORDER_WEI, "one executed order");
        uint256 value = _capValueUsd6(_hypeWei());
        assertEq(value, 9_967_817_640, "cap metric value after one order");
        assertLe(value, BALANCE_CAP_USD6, "within the cap");
        assertEq(uint256(BALANCE_CAP_USD6) - value, 32_182_360, "headroom below the cap");
    }

    /// @notice KNOWN LIMITATION (pinned, not desired): two buys sent while the first is still unexecuted both pass the
    ///         cap check on the same visible balance (0); after the queue runs the balance is two orders and exceeds
    ///         the cap by 9,935.635280 USDC, almost a whole order.
    function testKnownLimitationTwoDelayedBuysOvershootCap() public {
        _coreDeposit(CAP_FUNDING);
        _sendHeldBuys(2);
        CoreSimulatorLib.nextBlock();
        _settleWindow();

        assertEq(_hypeWei(), 2 * NET_ONE_ORDER_WEI, "two executed orders");
        assertEq(_hypeWei(), 49_839_088_200, "HYPE wei after two orders");
        uint256 value = _capValueUsd6(_hypeWei());
        assertEq(value, 19_935_635_280, "cap metric value after two orders");
        assertEq(value - BALANCE_CAP_USD6, 9_935_635_280, "overshoot of the cap with two delayed buys");
        _assertFurtherBuyRefusedOnceFillsAreVisible();
    }

    /// @notice KNOWN LIMITATION (pinned, not desired): three buys sent after their predecessors' windows but before any
    ///         execution all pass the cap on the balance 0. The overshoot is not "by one order": it grows by about
    ///         one order per unexecuted buy: 0 for one order, 9,935.635280 USDC for two, 19,903.452920 USDC for three.
    function testKnownLimitationThreeDelayedBuysOvershootCapGrowsWithOrders() public {
        _coreDeposit(CAP_FUNDING);
        uint256 usdcBefore = _usdcWei();
        _sendHeldBuys(3);
        assertEq(_usdcWei(), usdcBefore, "nothing executed on Core while the queue is held");
        CoreSimulatorLib.nextBlock();
        _settleWindow();

        assertEq(_hypeWei(), 3 * NET_ONE_ORDER_WEI, "three executed orders");
        assertEq(_hypeWei(), 74_758_632_300, "HYPE wei after three orders");
        assertEq(usdcBefore - _usdcWei(), 3 * _spotFillUsdcWei(CAP_ORDER_SZ), "USDC debited for three fills");
        uint256 value = _capValueUsd6(_hypeWei());
        assertEq(value, 29_903_452_920, "cap metric value after three orders");
        uint256 overshoot = value - BALANCE_CAP_USD6;
        assertEq(overshoot, 19_903_452_920, "overshoot of the cap with three delayed buys");

        // growth per unexecuted order: the second and the third add one executed order worth of value each
        uint256 oneOrderValue = _capValueUsd6(NET_ONE_ORDER_WEI);
        assertEq(oneOrderValue, 9_967_817_640, "value of one executed order");
        assertEq(overshoot - 9_935_635_280, oneOrderValue, "third order adds one more order to the overshoot");
        assertGt(overshoot, oneOrderValue, "the overshoot is larger than one order");
        _assertFurtherBuyRefusedOnceFillsAreVisible();
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "stored value equals the balances");
    }

    // ------------------------------------------------------------------
    // helpers (local to this file)
    // ------------------------------------------------------------------

    /// @dev Sends `count_` buys of `CAP_ORDER_SZ`, each after the previous window passed and the record was released,
    ///      without ever running a Core block: every buy sees the Core HYPE balance 0. The last record stays open.
    function _sendHeldBuys(uint256 count_) internal {
        for (uint256 i; i < count_; ++i) {
            _vault.execute(_spotOrder(true, BUY_LIMIT, CAP_ORDER_SZ, _nextCloid++));
            assertEq(_hypeWei(), 0, "the held queue has filled nothing: the cap sees balance 0");
            if (i + 1 < count_) {
                _passWindowWithoutCoreBlock();
            }
        }
    }

    /// @dev Passes the window and an L1 block by hand (no Core block), then refreshes market 55 so the record is
    ///      released by timing alone.
    function _passWindowWithoutCoreBlock() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record released by timing");
    }

    /// @dev Once the fills are visible, one more buy of the same size is refused with the cap data (balance plus order).
    function _assertFurtherBuyRefusedOnceFillsAreVisible() internal {
        uint256 valueUsd6 = _capValueUsd6(_hypeWei() + CAP_ORDER_SZ);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapExceeded.selector,
                HYPE_TOKEN,
                valueUsd6,
                BALANCE_CAP_USD6
            )
        );
        _vault.execute(_spotOrder(true, BUY_LIMIT, CAP_ORDER_SZ, _nextCloid++));
    }

    /// @dev The value the fuse's cap check computes: `wei * 40 USD / 1e8` in USD with 6 decimals, rounded up
    ///      (8 Core decimals, price 40 USD).
    function _capValueUsd6(uint256 hypeWei_) internal pure returns (uint256) {
        return (hypeWei_ * MARK_USD + 99) / 100;
    }

    function _depositAction(uint256 usdc6_) internal view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(_depositFuse),
            abi.encodeWithSelector(
                HyperCoreDepositFuse.enter.selector,
                HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: usdc6_})
            )
        );
    }

    function _expectRefreshRefused() internal {
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()));
        _refreshAndTotalAssets();
    }
}
