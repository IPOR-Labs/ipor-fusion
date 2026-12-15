// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";
import {CoreState} from "./simulation/hyper-core/CoreState.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";

/// @notice IL-9778: pins the offline simulator's reduce-only semantics to what was measured on HyperCore mainnet on
///         2026-12-03 (no position: rejected; position's side: rejected; opposite and larger: trimmed, never flipped).
contract HyperCoreSimulatorReduceOnlyTest is Test {
    uint32 internal constant HYPE_PERP = 150;
    // 1e8-scaled sizes as the CoreWriter limit order action carries them; HYPE has szDecimals 2 (1e8 -> 100 lots).
    uint64 internal constant SZ_040 = 40_000_000;
    uint64 internal constant SZ_020 = 20_000_000;
    uint64 internal constant SZ_010 = 10_000_000;
    uint64 internal constant SELL_PX = 35e8;
    uint64 internal constant BUY_PX = 45e8;

    HyperCore internal _core;
    address internal _acct = makeAddr("ACCT");

    function setUp() public {
        _core = CoreSimulatorLib.init();
        CoreSimulatorLib.setOfflineMode(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        CoreSimulatorLib.setPerpMakerFee(0);
        CoreSimulatorLib.forceAccountActivation(_acct);
        CoreSimulatorLib.forceSpotBalance(_acct, 0, 1_000e8);
        CoreSimulatorLib.forcePerpBalance(_acct, 50_000e6);
        CoreSimulatorLib.forcePerpLeverage(_acct, HYPE_PERP, 10);
        CoreSimulatorLib.setMarkPx(HYPE_PERP, 400_000);
    }

    function _order(bool isBuy_, uint64 sz_, bool reduceOnly_) internal {
        _core.executePerpLimitOrder(
            _acct,
            CoreState.LimitOrderAction({
                asset: HYPE_PERP,
                isBuy: isBuy_,
                limitPx: isBuy_ ? BUY_PX : SELL_PX,
                sz: sz_,
                reduceOnly: reduceOnly_,
                encodedTif: 3,
                cloid: 1
            })
        );
    }

    function _szi() internal view returns (int64) {
        return PrecompileLib.position(_acct, HYPE_PERP).szi;
    }

    function _openShort020() internal {
        _order(false, SZ_020, false);
        assertEq(_szi(), -20, "setup: short 0.20");
    }

    function testReduceOnlyWithoutPositionIsRejectedForBuyAndSell() public {
        _order(true, SZ_020, true);
        assertEq(_szi(), 0, "buy reduce-only without position must not fill");
        _order(false, SZ_020, true);
        assertEq(_szi(), 0, "sell reduce-only without position must not fill");
    }

    function testReduceOnlyOnPositionSideIsRejected() public {
        _openShort020();
        _order(false, SZ_010, true);
        assertEq(_szi(), -20, "sell reduce-only against a short must not fill");
    }

    function testReduceOnlyOppositeAndSmallerFillsFully() public {
        _openShort020();
        _order(true, SZ_010, true);
        assertEq(_szi(), -10, "0.10 buy against a 0.20 short leaves a 0.10 short");
    }

    function testReduceOnlyOppositeAndLargerIsTrimmedNeverFlips() public {
        _openShort020();
        uint256 spotBefore = PrecompileLib.spotBalance(_acct, 0).total;
        _order(true, SZ_040, true);
        assertEq(_szi(), 0, "0.40 buy against a 0.20 short fills 0.20 only, position goes to 0");
        assertEq(PrecompileLib.spotBalance(_acct, 0).total, spotBefore, "spot USDC unchanged by a perp fill");
    }

    function testReduceOnlyLongPositionIsTrimmedBySell() public {
        _order(true, SZ_020, false);
        assertEq(_szi(), 20, "setup: long 0.20");
        _order(false, SZ_040, true);
        assertEq(_szi(), 0, "0.40 sell against a 0.20 long fills 0.20 only");
    }

    function testNonReduceOnlyOrderIsUnchanged() public {
        _openShort020();
        _order(true, SZ_040, false);
        assertEq(_szi(), 20, "non-reduce-only 0.40 buy against a 0.20 short flips to a 0.20 long");
    }
}
