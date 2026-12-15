// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";
import {CoreState} from "./simulation/hyper-core/CoreState.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";

/// @notice IL-9771: pins the offline simulator's spot order semantics (unmatched IOC dropped, buy fee in the base
///         token). Both were confirmed on HyperEVM mainnet on 2026-12-07 (IL-9771 live check).
contract HyperCoreSimulatorSpotOrderTest is Test {
    uint32 internal constant SPOT_MARKET = 107;
    uint32 internal constant ASSET = 10000 + 107;
    uint64 internal constant HYPE_TOKEN = 150;
    uint64 internal constant USDC_TOKEN = 0;
    // spot price 40 USDC: precompile scale 10^(8 - szDecimals 2)
    uint64 internal constant PX_40 = 40e6;
    uint64 internal constant LIMIT_41 = 41e8;
    uint64 internal constant LIMIT_39 = 39e8;
    uint64 internal constant SZ_1 = 1e8;
    uint16 internal constant FEE = 4_000; // 0.4% of 1e6

    HyperCore internal _core;
    address internal _acct = makeAddr("ACCT");

    function setUp() public {
        _core = CoreSimulatorLib.init();
        CoreSimulatorLib.setOfflineMode(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        CoreSimulatorLib.setSpotMakerFee(FEE);
        CoreSimulatorLib.forceAccountActivation(_acct);
        CoreSimulatorLib.forceSpotBalance(_acct, USDC_TOKEN, 1_000e8);
        CoreSimulatorLib.forceSpotBalance(_acct, HYPE_TOKEN, 10e8);
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, PX_40);
    }

    function _order(bool isBuy_, uint64 limitPx_, uint8 tif_) internal {
        _core.executeSpotLimitOrder(
            _acct,
            CoreState.LimitOrderAction({
                asset: ASSET,
                isBuy: isBuy_,
                limitPx: limitPx_,
                sz: SZ_1,
                reduceOnly: false,
                encodedTif: tif_,
                cloid: 1
            })
        );
    }

    function _bal(uint64 token_) internal view returns (uint256) {
        return PrecompileLib.spotBalance(_acct, token_).total;
    }

    function testUnmatchedIocIsDroppedAndNeverFillsLater() public {
        uint256 usdc = _bal(USDC_TOKEN);
        uint256 hype = _bal(HYPE_TOKEN);
        _order(true, LIMIT_39, 3); // buy below market
        assertEq(_bal(USDC_TOKEN), usdc, "IOC buy: USDC untouched");
        assertEq(_bal(HYPE_TOKEN), hype, "IOC buy: HYPE untouched");

        // price falls through the dropped limit and several blocks pass: a resting order would fill now
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, 38e6);
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.nextBlock();
        assertEq(_bal(USDC_TOKEN), usdc, "dropped IOC must not fill after a price move: USDC");
        assertEq(_bal(HYPE_TOKEN), hype, "dropped IOC must not fill after a price move: HYPE");

        // unmatched IOC sell above market is dropped too
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, PX_40);
        _order(false, LIMIT_41, 3);
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, 42e6);
        CoreSimulatorLib.nextBlock();
        assertEq(_bal(USDC_TOKEN), usdc, "dropped IOC sell: USDC");
        assertEq(_bal(HYPE_TOKEN), hype, "dropped IOC sell: HYPE");
    }

    function testGtcStillRestsAndFillsWhenPriceCrosses() public {
        uint256 hype = _bal(HYPE_TOKEN);
        _order(true, LIMIT_39, 2); // GTC buy below market rests
        assertEq(_bal(HYPE_TOKEN), hype, "resting order does not fill at once");
        CoreSimulatorLib.setSpotPx(SPOT_MARKET, 38e6);
        CoreSimulatorLib.nextBlock();
        assertGt(_bal(HYPE_TOKEN), hype, "resting GTC fills after the price crosses");
    }

    function testMatchedIocBuyFillsAtSpotWithFeeInHype() public {
        uint256 usdc = _bal(USDC_TOKEN);
        uint256 hype = _bal(HYPE_TOKEN);
        _order(true, LIMIT_41, 3);
        assertEq(usdc - _bal(USDC_TOKEN), 40e8, "USDC debit is exactly size * spot price, no fee");
        // 1 HYPE bought, 0.4% fee taken in HYPE
        assertEq(_bal(HYPE_TOKEN) - hype, 1e8 - (1e8 * uint256(FEE)) / 1e6, "HYPE credit is net of the fee");
    }

    function testMatchedIocSellFillsAtSpotWithFeeInUsdc() public {
        uint256 usdc = _bal(USDC_TOKEN);
        uint256 hype = _bal(HYPE_TOKEN);
        _order(false, LIMIT_39, 3);
        assertEq(hype - _bal(HYPE_TOKEN), 1e8, "HYPE debit is the full size");
        assertEq(_bal(USDC_TOKEN) - usdc, 40e8 - (40e8 * uint256(FEE)) / 1e6, "USDC credit is net of the fee");
    }

    function testBuyWithoutFeeIsGrossBothSides() public {
        CoreSimulatorLib.setSpotMakerFee(0);
        uint256 usdc = _bal(USDC_TOKEN);
        uint256 hype = _bal(HYPE_TOKEN);
        _order(true, LIMIT_41, 3);
        assertEq(usdc - _bal(USDC_TOKEN), 40e8);
        assertEq(_bal(HYPE_TOKEN) - hype, 1e8);
    }
}
