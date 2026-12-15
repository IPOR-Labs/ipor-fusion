// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreOrderAdmissionParityBase} from "./HyperCoreOrderAdmissionParityBase.sol";

/// @title HyperCoreOrderFuseAdmissionParityTest
/// @notice Runs the shared admission parity suite against the existing `HyperCoreOrderFuse` (the reference). A green
///         run proves the parity base describes today's behaviour.
contract HyperCoreOrderFuseAdmissionParityTest is HyperCoreOrderAdmissionParityBase {
    function _deployOrderFuse() internal override returns (address) {
        return address(new HyperCoreOrderFuse(MARKET_ID));
    }

    function _errorSelectors() internal pure override returns (OrderFuseErrorSelectors memory) {
        return
            OrderFuseErrorSelectors({
                accountNotActivated: HyperCoreOrderFuse.HyperCoreOrderFuseAccountNotActivated.selector,
                marketNotGranted: HyperCoreOrderFuse.HyperCoreOrderFuseMarketNotGranted.selector,
                unsupportedPerpDex: HyperCoreOrderFuse.HyperCoreOrderFuseUnsupportedPerpDex.selector,
                perpDexNotConfigured: HyperCoreOrderFuse.HyperCoreOrderFusePerpDexNotConfigured.selector,
                invalidTif: HyperCoreOrderFuse.HyperCoreOrderFuseInvalidTif.selector,
                cloidRequired: HyperCoreOrderFuse.HyperCoreOrderFuseCloidRequired.selector,
                zeroAmount: HyperCoreOrderFuse.HyperCoreOrderFuseZeroAmount.selector,
                invalidLot: HyperCoreOrderFuse.HyperCoreOrderFuseInvalidLot.selector,
                exceedsMaxNotional: HyperCoreOrderFuse.HyperCoreOrderFuseExceedsMaxNotional.selector,
                positionCapExceeded: HyperCoreOrderFuse.HyperCoreOrderFusePositionCapExceeded.selector,
                markPriceUnavailable: HyperCoreOrderFuse.HyperCoreOrderFuseMarkPriceUnavailable.selector,
                reduceOnlyRequired: HyperCoreOrderFuse.HyperCoreOrderFuseReduceOnlyRequired.selector,
                pendingReductionNoPosition: HyperCoreOrderFuse.HyperCoreOrderFusePendingReductionNoPosition.selector,
                pendingReductionWrongSide: HyperCoreOrderFuse.HyperCoreOrderFusePendingReductionWrongSide.selector
            });
    }

    function _enterEventTopic() internal pure override returns (bytes32) {
        return HyperCoreOrderFuse.HyperCoreOrderFuseEnter.selector;
    }
}
