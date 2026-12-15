// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";
import {CoreState} from "./simulation/hyper-core/CoreState.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";
import {HLConstants} from "./simulation/src/common/HLConstants.sol";
import {ICoreWriter} from "./simulation/src/interfaces/ICoreWriter.sol";

/// @notice Pins the offline simulator's account mode model: CoreWriter action 16 sets the mode of the sender's own
///         account, the free perp USDC moves to spot when the mode becomes unified or portfolio margin, and a
///         positive realized perp result lands on spot USDC in those two modes only.
contract HyperCoreSimulatorAccountModeTest is Test {
    uint32 internal constant HYPE_PERP = 150;
    uint64 internal constant SZ_020 = 20_000_000;
    uint64 internal constant SELL_PX = 35e8;
    uint64 internal constant BUY_PX = 45e8;
    uint64 internal constant ENTRY_MARK = 400_000;
    // 0.20 HYPE (20 lots) closed 100_000 below entry: profit 2 USDC (6 decimals); 30_000 above entry: loss 0.6 USDC.
    uint64 internal constant PROFIT_MARK = 300_000;
    uint64 internal constant LOSS_MARK = 430_000;
    uint64 internal constant PROFIT_PERP = 2_000_000;
    uint64 internal constant LOSS_PERP = 600_000;
    uint64 internal constant START_PERP = 50_000e6;
    uint64 internal constant START_SPOT = 1_000e8;

    HyperCore internal _core;
    address internal _acct = makeAddr("ACCT");
    address internal _other = makeAddr("OTHER");
    // Spot USDC after the mode is set and before any trade; the switch to mode 2 or 3 moves the perp USDC here.
    uint64 internal _spotBase;

    function setUp() public {
        _core = CoreSimulatorLib.init();
        CoreSimulatorLib.setOfflineMode(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        CoreSimulatorLib.setPerpMakerFee(0);
        CoreSimulatorLib.forceAccountActivation(_acct);
        CoreSimulatorLib.forceAccountActivation(_other);
        CoreSimulatorLib.forceSpotBalance(_acct, 0, START_SPOT);
        CoreSimulatorLib.forcePerpBalance(_acct, START_PERP);
        CoreSimulatorLib.forcePerpLeverage(_acct, HYPE_PERP, 10);
        CoreSimulatorLib.setMarkPx(HYPE_PERP, ENTRY_MARK);
    }

    function _setMode(address sender_, address user_, uint8 mode_) internal {
        _core.executeRawAction(sender_, HLConstants.SET_ABSTRACTION_ACTION, abi.encode(user_, mode_));
    }

    function _mode(address user_) internal view returns (uint8) {
        return _core.readAccountMode(user_);
    }

    function _spot() internal returns (uint64) {
        return PrecompileLib.spotBalance(_acct, 0).total;
    }

    function _perp() internal returns (uint64) {
        return _core.readPerpBalance(_acct);
    }

    function _order(bool isBuy_, bool reduceOnly_) internal {
        _core.executePerpLimitOrder(
            _acct,
            CoreState.LimitOrderAction({
                asset: HYPE_PERP,
                isBuy: isBuy_,
                limitPx: isBuy_ ? BUY_PX : SELL_PX,
                sz: SZ_020,
                reduceOnly: reduceOnly_,
                encodedTif: 3,
                cloid: 1
            })
        );
    }

    /// @dev Sets the mode, restores the starting perp balance and closes a 0.20 short at `closeMark_`.
    function _openAndCloseShort(uint8 mode_, uint64 closeMark_) internal {
        if (mode_ != 0) {
            _setMode(_acct, _acct, mode_);
        }
        CoreSimulatorLib.forcePerpBalance(_acct, START_PERP);
        _spotBase = _spot();
        _order(false, false);
        assertEq(PrecompileLib.position(_acct, HYPE_PERP).szi, -20, "setup: short 0.20");
        CoreSimulatorLib.setMarkPx(HYPE_PERP, closeMark_);
        _order(true, true);
        assertEq(PrecompileLib.position(_acct, HYPE_PERP).szi, 0, "position closed");
    }

    function testModeDefaultsToZero() public view {
        assertEq(_mode(_acct), 0);
        assertEq(_mode(_other), 0);
    }

    function testActionSixteenSetsOwnAccountMode() public {
        _setMode(_acct, _acct, 1);
        assertEq(_mode(_acct), 1, "disabled");
        _setMode(_acct, _acct, 2);
        assertEq(_mode(_acct), 2, "unifiedAccount");
        _setMode(_acct, _acct, 3);
        assertEq(_mode(_acct), 3, "portfolioMargin");
        _setMode(_acct, _acct, 1);
        assertEq(_mode(_acct), 1, "back to disabled");
        assertEq(_mode(_other), 0, "other account untouched");
    }

    function testOutOfRangeValuesAreIgnored() public {
        _setMode(_acct, _acct, 2);
        _setMode(_acct, _acct, 0);
        assertEq(_mode(_acct), 2, "value 0 ignored");
        _setMode(_acct, _acct, 4);
        assertEq(_mode(_acct), 2, "value 4 ignored");
        _setMode(_acct, _acct, 255);
        assertEq(_mode(_acct), 2, "value 255 ignored");
    }

    function testAnotherAccountCannotBeChanged() public {
        _setMode(_acct, _other, 2);
        assertEq(_mode(_other), 0, "sender cannot set another account");
        assertEq(_mode(_acct), 0, "sender account untouched");
    }

    function testActionArrivesThroughCoreWriterQueue() public {
        bytes memory payload = abi.encodePacked(
            uint8(1),
            uint24(HLConstants.SET_ABSTRACTION_ACTION),
            abi.encode(_acct, HLConstants.ABSTRACTION_DISABLED)
        );
        vm.prank(_acct);
        ICoreWriter(0x3333333333333333333333333333333333333333).sendRawAction(payload);
        assertEq(_mode(_acct), 0, "not applied before the block advances");
        CoreSimulatorLib.nextBlock();
        assertEq(_mode(_acct), 1, "applied by the queued action");
    }

    function testSwitchToUnifiedMovesPerpUsdcToSpotAndBackDoesNot() public {
        uint64 total = _spot() + START_PERP * 100;
        _setMode(_acct, _acct, 2);
        assertEq(_perp(), 0, "free perp USDC moved off the perp balance");
        assertEq(_spot(), total, "spot holds everything, total unchanged");

        _setMode(_acct, _acct, 1);
        assertEq(_perp(), 0, "switching back to disabled does not move it back");
        assertEq(_spot(), total, "spot unchanged by the return");
    }

    function testSwitchToDisabledKeepsPerpUsdcInPlace() public {
        _setMode(_acct, _acct, 1);
        assertEq(_perp(), START_PERP, "perp balance untouched");
        assertEq(_spot(), START_SPOT, "spot untouched");
    }

    function testProfitInDefaultAndDisabledModeGoesToPerp() public {
        for (uint8 mode = 0; mode <= 1; mode++) {
            uint256 snapshot = vm.snapshotState();
            _openAndCloseShort(mode, PROFIT_MARK);
            assertEq(_perp(), START_PERP + PROFIT_PERP, "profit on the perp balance");
            assertEq(_spot(), _spotBase, "spot USDC unchanged");
            vm.revertToState(snapshot);
        }
    }

    function testProfitInUnifiedAndPortfolioModeGoesToSpot() public {
        for (uint8 mode = 2; mode <= 3; mode++) {
            uint256 snapshot = vm.snapshotState();
            _openAndCloseShort(mode, PROFIT_MARK);
            assertEq(_perp(), START_PERP, "perp balance gets no profit");
            assertEq(_spot(), _spotBase + PROFIT_PERP * 100, "profit on spot USDC, 8 decimals");
            vm.revertToState(snapshot);
        }
    }

    /// @dev For modes 2 and 3 this pins the simulator's simplification (a loss is still charged to the perp
    /// balance), not measured Core behaviour.
    function testLossStaysOnPerpBalanceInEveryMode() public {
        for (uint8 mode = 0; mode <= 3; mode++) {
            uint256 snapshot = vm.snapshotState();
            _openAndCloseShort(mode, LOSS_MARK);
            assertEq(_perp(), START_PERP - LOSS_PERP, "loss charged to the perp balance");
            assertEq(_spot(), _spotBase, "spot USDC unchanged");
            vm.revertToState(snapshot);
        }
    }

    function testLongProfitInUnifiedModeGoesToSpot() public {
        _setMode(_acct, _acct, 2);
        CoreSimulatorLib.forcePerpBalance(_acct, START_PERP);
        _spotBase = _spot();
        _order(true, false);
        assertEq(PrecompileLib.position(_acct, HYPE_PERP).szi, 20, "setup: long 0.20");
        CoreSimulatorLib.setMarkPx(HYPE_PERP, ENTRY_MARK + 100_000);
        _order(false, true);
        assertEq(PrecompileLib.position(_acct, HYPE_PERP).szi, 0, "position closed");
        assertEq(_perp(), START_PERP, "perp balance gets no profit");
        assertEq(_spot(), _spotBase + PROFIT_PERP * 100, "profit on spot USDC");
    }
}
