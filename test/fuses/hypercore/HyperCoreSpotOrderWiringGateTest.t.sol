// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCoreTestHelper, HyperCoreMarkerOnlyCapitalFlowPreHook} from "./HyperCoreTestHelper.sol";
import {HyperCoreSpotOrderTestBase} from "./HyperCoreSpotOrderTestBase.sol";

/// @title HyperCoreSpotOrderWiringGateTest
/// @notice Wiring gate (check 7) of `HyperCoreSpotOrderFuse` for buys and for sells (IL-9771): the six
///         share-priced selectors must share one CapitalFlow pre-hook that carries the marker.
///         Complements the mock-level admission suite (each selector unwired, all six on a markerless hook, `mint` on a
///         foreign hook) with: every selector on a second marker hook, on a markerless hook, on an EOA; the `deposit` reference hook that is an EOA,
///         lacks the marker, returns a wrong id, a short reply or reverts; two different marker hooks on different
///         selectors; the first mismatch in selector order; re-wiring; a swapped marker hook; and the position of the
///         gate relative to the other checks. Every refusal is asserted with full revert data and no new CoreWriter
///         action.
/// @dev Default order: 5 HYPE at 40 USD; fund both sides first because the balance checks run before the gate.
contract HyperCoreSpotOrderWiringGateTest is HyperCoreSpotOrderTestBase {
    /// @dev 1000 USDC and 10 HYPE on Core.
    function _fund() internal {
        _setUsdc(1_000e8);
        _setHype(10e8);
    }

    function _markerHook() internal returns (address) {
        return address(new HyperCoreMarkerOnlyCapitalFlowPreHook());
    }

    /// @dev Expects `err_` from the order and no new CoreWriter action.
    function _assertRefused(bytes memory err_, bool isBuy_, uint64 limitPx_, uint64 sz_, uint128 cloid_) internal {
        uint256 callsBefore = _writerCallCount();
        vm.expectRevert(err_);
        _spotOrder(SPOT_INDEX, isBuy_, limitPx_, sz_, cloid_);
        assertEq(_writerCallCount(), callsBefore, "refused order sent no CoreWriter action");
        assertFalse(_isPending(), "refused order left no pending record");
    }

    function _assertBuyRefused(bytes memory err_) internal {
        _assertRefused(err_, true, PX_40, SZ_5, CLOID);
    }

    function _assertSellRefused(bytes memory err_) internal {
        _assertRefused(err_, false, PX_40, SZ_5, CLOID);
    }

    /// @dev The same refusal for the default buy and the default sell.
    function _assertBothRefused(bytes memory err_) internal {
        _assertBuyRefused(err_);
        _assertSellRefused(err_);
    }

    function _assertAdmitted(bool isBuy_) internal {
        uint256 callsBefore = _writerCallCount();
        _spotOrder(isBuy_, PX_40, SZ_5);
        assertEq(_writerCallCount(), callsBefore + 1, "admitted order sent one CoreWriter action");
        assertTrue(_isPending(), "admitted order left a pending record");
    }

    // ---------------------------------------------------------------------
    // Wired vault
    // ---------------------------------------------------------------------

    function testBuyAdmittedWhenAllSixSelectorsShareOneMarkerHook() public {
        _fund();
        _assertAdmitted(true);
    }

    function testSellAdmittedWhenAllSixSelectorsShareOneMarkerHook() public {
        _fund();
        _assertAdmitted(false);
    }

    /// @dev The gate identifies the hook by marker, not by address: a different marker hook on all six selectors passes.
    function testBuyAdmittedWithASwappedMarkerHook() public {
        _fund();
        HyperCoreTestHelper.wireFlows(address(vault), _markerHook());
        _assertAdmitted(true);
    }

    function testSellAdmittedWithASwappedMarkerHook() public {
        _fund();
        HyperCoreTestHelper.wireFlows(address(vault), _markerHook());
        _assertAdmitted(false);
    }

    // ---------------------------------------------------------------------
    // One selector on a different hook
    // ---------------------------------------------------------------------

    /// @dev `deposit` is the reference: when it is the odd one out, the first selector compared with it
    ///      (`depositWithPermit`) reports the original hook.
    function testEachSelectorOnASecondMarkerHookIsRefused() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            address original = _markerHook();
            HyperCoreTestHelper.wireFlows(address(vault), original);
            address second = _markerHook();
            _wireFlowTo(selectors[i], second);
            bytes memory err = i == 0
                ? _notWiredRevertData(selectors[1], original)
                : _notWiredRevertData(selectors[i], second);
            _assertBothRefused(err);
        }
    }

    function testEachSelectorOnAMarkerlessHookIsRefused() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _wireCapitalFlow();
            address markerless = address(new NoMarkerHook());
            _wireFlowTo(selectors[i], markerless);
            // For `deposit` the reference hook itself fails the marker test and is reported under `deposit`.
            _assertBothRefused(_notWiredRevertData(selectors[i], markerless));
        }
    }

    function testEachSelectorOnAnEoaIsRefused() public {
        _fund();
        address eoa = makeAddr("hookEoa");
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _wireCapitalFlow();
            _wireFlowTo(selectors[i], eoa);
            _assertBothRefused(_notWiredRevertData(selectors[i], eoa));
        }
    }

    // ---------------------------------------------------------------------
    // The reference hook (`deposit`) is not a CapitalFlow hook
    // ---------------------------------------------------------------------

    /// @dev All six selectors agree with each other, so only the marker test can refuse.
    function _assertAllSixOn(address hook_) internal {
        HyperCoreTestHelper.wireFlows(address(vault), hook_);
        _assertBothRefused(_notWiredRevertData(_depositSelector(), hook_));
    }

    function _depositSelector() internal pure returns (bytes4) {
        return _flowSelectors()[0];
    }

    function testAllSixOnAnEoaIsRefused() public {
        _fund();
        _assertAllSixOn(makeAddr("allSixEoa"));
    }

    function testAllSixOnAHookWithAWrongMarkerIdIsRefused() public {
        _fund();
        _assertAllSixOn(address(new WrongIdHook()));
    }

    function testAllSixOnAHookWithAShortMarkerReplyIsRefused() public {
        _fund();
        _assertAllSixOn(address(new ShortReplyHook()));
    }

    function testAllSixOnAHookWhoseMarkerCallRevertsIsRefused() public {
        _fund();
        _assertAllSixOn(address(new RevertingMarkerHook()));
    }

    function testAllSixOnAHookWithALongMarkerReplyIsRefused() public {
        _fund();
        _assertAllSixOn(address(new LongReplyHook()));
    }

    // ---------------------------------------------------------------------
    // Several selectors differ
    // ---------------------------------------------------------------------

    function testTwoMarkerHooksOnDifferentSelectorsAreRefusedAtTheFirstOfTheSecondGroup() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        address first = _markerHook();
        address second = _markerHook();
        HyperCoreTestHelper.wireFlows(address(vault), first);
        _wireFlowTo(selectors[3], second);
        _wireFlowTo(selectors[4], second);
        _wireFlowTo(selectors[5], second);
        _assertBothRefused(_notWiredRevertData(selectors[3], second));
    }

    function testTwoMarkerHooksSplitThreeAndThreeAreRefusedAtTheFirstSelectorOfTheSecondGroup() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        address first = _markerHook();
        address second = _markerHook();
        HyperCoreTestHelper.wireFlows(address(vault), second);
        _wireFlowTo(selectors[0], first);
        _wireFlowTo(selectors[1], first);
        _wireFlowTo(selectors[2], first);
        // `deposit` (first) is the reference: the first selector off it is `withdraw` (second).
        _assertBothRefused(_notWiredRevertData(selectors[3], second));
    }

    function testFirstUnwiredSelectorInOrderIsReported() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        _unwireFlow(selectors[2]);
        _unwireFlow(selectors[4]);
        _assertBothRefused(_notWiredRevertData(selectors[2], address(0)));
    }

    function testAllSixUnwiredIsReportedUnderDeposit() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _unwireFlow(selectors[i]);
        }
        _assertBothRefused(_notWiredRevertData(selectors[0], address(0)));
    }

    // ---------------------------------------------------------------------
    // Re-wiring
    // ---------------------------------------------------------------------

    function testBuyAdmittedAgainAfterRewiringAUnwiredSelector() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        _unwireFlow(selectors[5]);
        _assertBuyRefused(_notWiredRevertData(selectors[5], address(0)));
        _wireCapitalFlow();
        _assertAdmitted(true);
    }

    function testSellAdmittedAgainAfterRewiringAUnwiredSelector() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        _unwireFlow(selectors[5]);
        _assertSellRefused(_notWiredRevertData(selectors[5], address(0)));
        _wireCapitalFlow();
        _assertAdmitted(false);
    }

    /// @dev The gate reads the live configuration on every call: breaking the wiring after an admitted order refuses
    ///      the next order (after the pending window).
    function testBreakingTheWiringAfterAnAdmittedOrderRefusesTheNextOne() public {
        _fund();
        _assertAdmitted(true);
        vm.warp(block.timestamp + 1 days);
        _nextCoreBlock();
        _unwireFlow(_flowSelectors()[3]);
        bytes memory err = _notWiredRevertData(_flowSelectors()[3], address(0));
        _assertRefusedKeepingPending(err);
    }

    function _assertRefusedKeepingPending(bytes memory err_) internal {
        uint256 callsBefore = _writerCallCount();
        vm.expectRevert(err_);
        _spotOrder(false, PX_40, SZ_5);
        assertEq(_writerCallCount(), callsBefore, "refused sell sent no CoreWriter action");
    }

    // ---------------------------------------------------------------------
    // Position of the gate among the checks
    // ---------------------------------------------------------------------

    function testEarlierChecksReportBeforeTheGate() public {
        _fund();
        _unwireFlow(_flowSelectors()[0]);

        // Stage 3: cloid.
        _assertRefused(
            abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseCloidRequired.selector),
            true,
            PX_40,
            SZ_5,
            0
        );
        // Band.
        _assertRefused(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFusePriceOutsideBand.selector,
                true,
                uint64(41e8),
                uint256(40e8),
                DEFAULT_BAND_BPS
            ),
            true,
            41e8,
            SZ_5,
            CLOID
        );
        _assertRefused(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFusePriceOutsideBand.selector,
                false,
                uint64(39e8),
                uint256(40e8),
                DEFAULT_BAND_BPS
            ),
            false,
            39e8,
            SZ_5,
            CLOID
        );
    }

    function testNotionalCapReportsBeforeTheGate() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.maxNotionalUsd6 = 100e6;
        _applyGrants(grants);
        _unwireFlow(_flowSelectors()[0]);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseExceedsMaxNotional.selector,
            uint256(200e6),
            uint88(100e6)
        );
        _assertBothRefused(err);
    }

    /// @dev The wiring gate runs before the buy-only balance cap: unwired, the cap is never reached.
    function testGateReportsBeforeTheBalanceCapOnABuy() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.capUsd6 = 100e6;
        _applyGrants(grants);
        _unwireFlow(_flowSelectors()[0]);
        _assertBuyRefused(_notWiredRevertData(_flowSelectors()[0], address(0)));

        _wireCapitalFlow();
        // 10 HYPE held + 5 bought = 15 HYPE at 40 USD.
        _assertBuyRefused(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapExceeded.selector,
                HYPE_TOKEN,
                uint256(600e6),
                uint128(100e6)
            )
        );
    }

    /// @dev A sell is not subject to the balance cap: with a zero cap it is admitted once wired, refused when unwired.
    function testSellIgnoresTheBalanceCapButNotTheGate() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.capUsd6 = 1;
        _applyGrants(grants);
        _unwireFlow(_flowSelectors()[1]);
        _assertSellRefused(_notWiredRevertData(_flowSelectors()[1], address(0)));
        _wireCapitalFlow();
        _assertAdmitted(false);
    }

    function testGateReportsBeforeTheNavJumpFloorCheck() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.navFloor = false;
        _applyGrants(grants);
        _unwireFlow(_flowSelectors()[0]);
        _assertBothRefused(_notWiredRevertData(_flowSelectors()[0], address(0)));
    }

    /// @dev Underfunded orders report the balance whichever selector is unwired.
    function testBalanceIsCheckedBeforeTheGateForEverySelector() public {
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _wireCapitalFlow();
            _unwireFlow(selectors[i]);
            _assertBuyRefused(
                abi.encodeWithSelector(
                    HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInsufficientBalance.selector,
                    USDC_TOKEN,
                    uint256(0),
                    uint256(200e8)
                )
            );
            _assertSellRefused(
                abi.encodeWithSelector(
                    HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInsufficientBalance.selector,
                    HYPE_TOKEN,
                    uint256(0),
                    uint256(5e8)
                )
            );
        }
    }

    function testGateErrorSelectorMatchesTheWiringLib() public pure {
        assertEq(
            HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
            bytes4(keccak256("HyperCorePreHooksNotWired(bytes4,address)")),
            "error signature"
        );
    }
}

/// @dev Has code but no marker function.
contract NoMarkerHook {
    function run(bytes4) external {}
}

/// @dev Answers the marker call with a different id.
contract WrongIdHook {
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("ipor.fusion.hypercore.SomeOtherHook");
    }

    function run(bytes4) external {}
}

/// @dev Answers every call with one byte.
contract ShortReplyHook {
    fallback() external {
        assembly {
            mstore(0, shl(248, 1))
            return(0, 1)
        }
    }
}

/// @dev Answers every call with 64 bytes whose first word is the right marker.
contract LongReplyHook {
    fallback() external {
        bytes32 id = HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID;
        assembly {
            mstore(0, id)
            mstore(32, id)
            return(0, 64)
        }
    }
}

/// @dev Reverts on every call.
contract RevertingMarkerHook {
    fallback() external {
        revert("no marker");
    }
}
