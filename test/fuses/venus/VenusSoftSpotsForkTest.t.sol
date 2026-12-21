// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MoonwellSupplyFuse, MoonwellSupplyFuseExitData} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {MoonwellEnableMarketFuse} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @notice Shared helpers of the soft spot suites: event counting and a position opener
abstract contract VenusSoftSpotsBase is VenusForkTestBase {
    bytes32 internal constant TOPIC_BORROW_EXITED = keccak256("MoonwellBorrowExited(address,address,address,uint256)");
    bytes32 internal constant TOPIC_SUPPLY_EXIT = keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)");

    /// @dev Supplies `collateral_` BTCB, enters vBTC and borrows `borrow_` USDT through the fuses
    function _openPosition(uint256 collateral_, uint256 borrow_) internal {
        deal(C.BTCB, address(vault), collateral_);
        _supply(C.BTCB, collateral_);
        _enable(C.V_BTC);
        _borrow(C.USDT, borrow_);
    }

    /// @dev Number of logs emitted by the vault (fuses run by delegatecall) with `topic_`
    function _count(Vm.Log[] memory logs_, bytes32 topic_) internal view returns (uint256 hits_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                ++hits_;
            }
        }
    }

    /// @dev Data of the single vault log with `topic_`; asserts that there is exactly one
    function _single(Vm.Log[] memory logs_, bytes32 topic_) internal returns (bytes memory data_) {
        assertEq(_count(logs_, topic_), 1, "exactly one matching event");
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                data_ = logs_[i].data;
            }
        }
    }
}

/// @title VenusSoftSpotsForkTest
/// @notice IL-9833. Soft spots of the Moonwell fuses on the Venus core pool (market 64): refusals of
///         `exitMarket` (reverts with the vendor code), the overpaid repay, the treasury fee and a revoked debt substrate.
contract VenusSoftSpotsForkTest is VenusSoftSpotsBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 48;
    }

    /// @dev Vendor codes measured on the fork: NONZERO_BORROW_BALANCE = 12 (own debt in the market),
    ///      REJECTION = 14 (the collateral is needed for the debt)
    uint256 private constant CODE_NONZERO_BORROW_BALANCE = 12;
    uint256 private constant CODE_REJECTION = 14;

    function testExitMarketRefusalRevertsWithVenusCode() public {
        _openPosition(OPEN_COLLATERAL_BTCB, OPEN_BORROW_USDT);
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "the borrow entered vUSDT");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC is entered");

        // refused by Venus: own debt in this market
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                C.V_USDT,
                CODE_NONZERO_BORROW_BALANCE
            ),
            address(enableFuse),
            _disableData(C.V_USDT)
        );
        // refused by Venus: the collateral is needed for the debt
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                C.V_BTC,
                CODE_REJECTION
            ),
            address(enableFuse),
            _disableData(C.V_BTC)
        );

        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "vUSDT membership unchanged");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC membership unchanged");
    }

    function testEnterMarketsRefusalByVenusIsPinned() public {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _pauseAction(C.V_BTC, ACTION_ENTER_MARKET);

        // measured: Venus reverts (it does not return an error code), so the fuse does not report an event
        _expectExecRevertText("action is paused", address(enableFuse), _enableData(C.V_BTC));
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC was not entered");
    }

    function testOverpaidRepayReportsRequestedAmount() public {
        uint256 debt = 20_000e18;
        _openPosition(OPEN_COLLATERAL_BTCB, debt);
        // same block as the borrow: nothing accrued
        assertEq(_debt(C.V_USDT), debt, "debt before the repay");
        uint256 requested = 30_000e18;
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));

        vm.recordLogs();
        _repay(C.USDT, requested);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(usdtBefore - IERC20(C.USDT).balanceOf(address(vault)), debt, "only the debt left the vault");
        assertEq(_debt(C.V_USDT), 0, "debt is zero");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance is revoked");
        (, , , uint256 reported) = abi.decode(_single(logs, TOPIC_BORROW_EXITED), (address, address, address, uint256));
        assertEq(reported, requested, "the event carries the requested amount, not the repaid one");
    }

    function testTreasuryFeeIsNotReflectedInEventOrValuation() public {
        _supply(C.USDT, 50_000e18);
        _setTreasuryPercent(1e16); // 1%
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));
        uint256 requested = 10_000e18;

        vm.recordLogs();
        _withdraw(C.USDT, requested);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(address(vault)) - usdtBefore, 9_900e18, "the vault received 99%");
        (, , , uint256 reported) = abi.decode(_single(logs, TOPIC_SUPPLY_EXIT), (address, address, address, uint256));
        assertEq(reported, requested, "the event shows the requested amount");
        _assertNavMatchesVenus("after the withdrawal with a treasury fee");
        assertApproxEqAbs(_marketBalance(), 40_000e18, VALUE_TOLERANCE, "the rest is valued without any fee");
    }

    function testRevokedDebtSubstrateOverstatesValue() public {
        _openPosition(OPEN_COLLATERAL_BTCB, 20_000e18);
        _refresh();
        uint256 before_ = _marketBalance();
        assertGt(before_, 0, "position has a value");
        uint256 debt = _debt(C.V_USDT);
        assertEq(debt, 20_000e18, "debt");

        address[] memory withoutDebt = new address[](3);
        withoutDebt[0] = C.V_USDC;
        withoutDebt[1] = C.V_BTC;
        withoutDebt[2] = C.V_WBNB;
        _grantSubstrates(withoutDebt);
        _refresh();
        // the debt of the revoked substrate is not counted: the value grows by exactly the debt (USDT is the base asset)
        uint256 debtInUsdt = debt;
        emit log_named_decimal_uint("overstatement", _marketBalance() - before_, 18);
        assertApproxEqAbs(_marketBalance(), before_ + debtInUsdt, VALUE_TOLERANCE, "value overstated by the debt");

        address[] memory all = new address[](4);
        all[0] = C.V_USDT;
        all[1] = C.V_USDC;
        all[2] = C.V_BTC;
        all[3] = C.V_WBNB;
        _grantSubstrates(all);
        _refresh();
        assertApproxEqAbs(_marketBalance(), before_, VALUE_TOLERANCE, "value is back after the re-grant");
        _assertNavMatchesVenus("re-granted");
    }
}

/// @title VenusStaleOracleForkTest
/// @notice IL-9833. The Venus oracle (resilient oracle) is stale after 7 days. Only the Venus calls that read
///         it (a withdrawal of entered collateral) fail; refresh, withdrawal of supply that is not entered and a
///         repay do not need it.
/// @dev Only claims about the Venus oracle. The vault middleware of this suite uses direct Chainlink feeds, which
///      `PriceOracleMiddleware` does not check for staleness, so the post-action refresh keeps working. With
///      `ChainlinkGuardedPriceFeed` the refresh would revert with `StalePrice()` instead.
///      Single test: it calls `vm.warp`.
contract VenusStaleOracleForkTest is VenusSoftSpotsBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 49;
    }

    function testStaleVenusOracleBlocksOnlyCollateralWithdrawal() public {
        _openPosition(OPEN_COLLATERAL_BTCB, OPEN_BORROW_USDT);
        deal(C.USDC, address(vault), 5_000e18);
        _supply(C.USDC, 5_000e18);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC is not entered");

        vm.warp(block.timestamp + 7 days);

        _refresh();
        assertGt(_marketBalance(), 0, "refresh works");

        uint256 usdcBefore = IERC20(C.USDC).balanceOf(address(vault));
        _withdraw(C.USDC, 1_000e18);
        assertEq(IERC20(C.USDC).balanceOf(address(vault)) - usdcBefore, 1_000e18, "non-entered supply withdrawn");

        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));
        _repay(C.USDT, 1_000e18);
        assertEq(usdtBefore - IERC20(C.USDT).balanceOf(address(vault)), 1_000e18, "repay works");

        // measured: the entered collateral needs the Venus oracle
        _expectExecRevertText("invalid resilient oracle price", address(supplyFuse), _exitData(C.BTCB, 1e17));
    }

    function _exitData(address asset_, uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(MoonwellSupplyFuse.exit, (MoonwellSupplyFuseExitData(asset_, amount_)));
    }
}

/// @title VenusDustExitForkTest
/// @notice IL-9833. A full exit with `type(uint256).max` can leave one vToken unit of dust (the underlying balance
///         is rounded down against the exchange rate); a second full exit then reverts for the Alpha.
/// @dev Single test: it calls `vm.roll`.
contract VenusDustExitForkTest is VenusSoftSpotsBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 50;
    }

    function testSecondFullExitOnDustRevertsForAlpha() public {
        _supply(C.USDT, 12_345_678_901_234_567_891_234);
        _roll(1_000);
        bytes memory exitData = abi.encodeCall(
            MoonwellSupplyFuse.exit,
            (MoonwellSupplyFuseExitData(C.USDT, type(uint256).max))
        );

        _exec(address(supplyFuse), exitData);
        // test condition: the first full exit left dust
        uint256 dust = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        assertGt(dust, 0, "dust is left in vUSDT");
        // and it is at most one vToken unit (the exchange rate is above 1e18)
        assertLe(dust, 1, "dust is at most one vToken unit");

        // measured: Venus refuses to redeem an amount worth zero vTokens
        _expectExecRevertText("redeemTokens zero", address(supplyFuse), exitData);
    }
}
