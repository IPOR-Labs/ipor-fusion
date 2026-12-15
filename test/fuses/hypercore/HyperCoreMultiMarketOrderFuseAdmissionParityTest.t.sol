// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreOrderAdmissionParityBase} from "./HyperCoreOrderAdmissionParityBase.sol";

/// @title HyperCoreMultiMarketOrderFuseAdmissionParityTest
/// @notice Runs the shared admission parity suite against `HyperCoreMultiMarketOrderFuse`. The two fuses have different
///         error selectors, so a green test proves the new fuse's own code ran. Adds constructor and selector checks.
contract HyperCoreMultiMarketOrderFuseAdmissionParityTest is HyperCoreOrderAdmissionParityBase {
    function _deployOrderFuse() internal override returns (address) {
        return address(new HyperCoreMultiMarketOrderFuse(MARKET_ID));
    }

    function _errorSelectors() internal pure override returns (OrderFuseErrorSelectors memory) {
        return
            OrderFuseErrorSelectors({
                accountNotActivated: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFuseAccountNotActivated
                    .selector,
                marketNotGranted: HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseMarketNotGranted.selector,
                unsupportedPerpDex: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFuseUnsupportedPerpDex
                    .selector,
                perpDexNotConfigured: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFusePerpDexNotConfigured
                    .selector,
                invalidTif: HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseInvalidTif.selector,
                cloidRequired: HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseCloidRequired.selector,
                zeroAmount: HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseZeroAmount.selector,
                invalidLot: HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseInvalidLot.selector,
                exceedsMaxNotional: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFuseExceedsMaxNotional
                    .selector,
                positionCapExceeded: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFusePositionCapExceeded
                    .selector,
                markPriceUnavailable: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFuseMarkPriceUnavailable
                    .selector,
                reduceOnlyRequired: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFuseReduceOnlyRequired
                    .selector,
                pendingReductionNoPosition: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFusePendingReductionNoPosition
                    .selector,
                pendingReductionWrongSide: HyperCoreMultiMarketOrderFuse
                    .HyperCoreMultiMarketOrderFusePendingReductionWrongSide
                    .selector
            });
    }

    function _enterEventTopic() internal pure override returns (bytes32) {
        return HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseEnter.selector;
    }

    /// @notice The new fuse reuses the old enter data struct, so both `enter` selectors must be identical.
    function testEnterSelectorEqualsHyperCoreOrderFuseEnterSelector() public pure {
        assertEq(
            HyperCoreMultiMarketOrderFuse.enter.selector,
            HyperCoreOrderFuse.enter.selector,
            "enter selector must match the old fuse"
        );
    }

    function testConstructorRevertsOnZeroMarketId() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseInvalidMarketId.selector)
        );
        new HyperCoreMultiMarketOrderFuse(0);
    }

    function testVersionAndMarketIdAreSet() public {
        HyperCoreMultiMarketOrderFuse fuse = new HyperCoreMultiMarketOrderFuse(MARKET_ID);
        assertEq(fuse.VERSION(), address(fuse), "VERSION is the fuse address");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "MARKET_ID is stored");
    }
}
