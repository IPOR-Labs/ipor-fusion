// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {HyperCoreSpotOrderTestBase} from "./HyperCoreSpotOrderTestBase.sol";

/// @title HyperCoreSpotOrderFuseTest
/// @notice Mock-level admission of `HyperCoreSpotOrderFuse` (IL-9771): the exact CoreWriter payload, the pending
///         record and events of an admitted buy and sell, and every refusal of the first three admission stages and
///         of the balance and wiring stages, each asserted with its full revert data and with no new CoreWriter
///         action. Band, notional, balance cap and arithmetic boundaries belong to the sibling suites.
/// @dev Default order: 5 HYPE (`5e8`) at `40e8` (40 USD), reference price 40 USD, so a buy needs `200e8` USDC Core wei
///      and a sell needs `5e8` HYPE Core wei. The pair is granted with a 1000 USD notional cap, 100 bps and 60 s.
contract HyperCoreSpotOrderFuseTest is HyperCoreSpotOrderTestBase {
    /// @dev Local copies of the emitted events, for `vm.expectEmit`.
    event HyperCoreActionEnqueued(
        uint256 nonce,
        uint8 actionClass,
        uint8 settlementMode,
        uint64 pendingUntil,
        uint256 cachedValueWad,
        uint64 enqueuedL1Block,
        uint64 enqueuedEvmBlock,
        uint24 actionId,
        bytes32 payloadHash
    );
    event HyperCoreSpotOrderFuseEnter(
        address version,
        uint32 spotIndex,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        uint128 cloid
    );

    uint64 internal constant USDC_FOR_BUY = 200e8;
    uint64 internal constant HYPE_FOR_SELL = 5e8;

    // ---------------------------------------------------------------------
    // Local helpers
    // ---------------------------------------------------------------------

    /// @dev 1000 USDC and 10 HYPE on Core: enough for the default buy or sell with room to spare.
    function _fund() internal {
        _setUsdc(1_000e8);
        _setHype(10e8);
    }

    /// @dev Expects `err_` from the default order on pair 107 and no new CoreWriter action.
    function _assertRefused(bytes memory err_, bool isBuy_, uint64 limitPx_, uint64 sz_, uint128 cloid_) internal {
        _assertRefusedOn(err_, SPOT_INDEX, isBuy_, limitPx_, sz_, cloid_);
    }

    function _assertRefusedOn(
        bytes memory err_,
        uint32 spotIndex_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        uint128 cloid_
    ) internal {
        uint256 callsBefore = _writerCallCount();
        vm.expectRevert(err_);
        _spotOrder(spotIndex_, isBuy_, limitPx_, sz_, cloid_);
        assertEq(_writerCallCount(), callsBefore, "refused order sent no CoreWriter action");
    }

    /// @dev Refusal of the default buy.
    function _assertBuyRefused(bytes memory err_) internal {
        _assertRefused(err_, true, PX_40, SZ_5, CLOID);
    }

    /// @dev Refusal of the default sell.
    function _assertSellRefused(bytes memory err_) internal {
        _assertRefused(err_, false, PX_40, SZ_5, CLOID);
    }

    /// @dev The default buy is admitted: exactly one new CoreWriter action.
    function _assertBuyAdmitted() internal {
        uint256 callsBefore = _writerCallCount();
        _spotOrder(true, PX_40, SZ_5);
        assertEq(_writerCallCount(), callsBefore + 1, "admitted order sent one CoreWriter action");
    }

    function _marketNotGranted(uint32 spotIndex_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseMarketNotGranted.selector, spotIndex_);
    }

    function _insufficient(uint64 token_, uint256 available_, uint256 required_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInsufficientBalance.selector,
                token_,
                available_,
                required_
            );
    }

    // ---------------------------------------------------------------------
    // Constructor and marker
    // ---------------------------------------------------------------------

    function testConstructorStoresMarketIdAndVersion() public view {
        assertEq(spotFuse.MARKET_ID(), MARKET_ID, "market id");
        assertEq(spotFuse.VERSION(), address(spotFuse), "version is the fuse itself");
    }

    function testConstructorRevertsOnZeroMarketId() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidMarketId.selector));
        new HyperCoreSpotOrderFuse(0);
    }

    function testFuseDoesNotAnswerPendingSafeMarker() public view {
        bytes4 markerSelector = bytes4(keccak256("isHyperCorePendingSafe(bytes4)"));
        assertEq(markerSelector, bytes4(0xaa3c22d8), "marker selector literal");

        (bool spotAnswers, ) = address(spotFuse).staticcall(
            abi.encodeWithSelector(markerSelector, HyperCoreSpotOrderFuse.enter.selector)
        );
        assertFalse(spotAnswers, "spot order fuse carries no pending-safe marker");

        // Control: the perp order fuse does answer the same call, so the selector reaches a real marker.
        (bool perpAnswers, bytes memory perpResult) = address(perpFuse).staticcall(
            abi.encodeWithSelector(markerSelector, HyperCoreMultiMarketOrderFuse.enter.selector)
        );
        assertTrue(perpAnswers, "perp order fuse answers the marker call");
        assertEq(abi.decode(perpResult, (bool)), true, "perp enter is pending-safe");
    }

    // ---------------------------------------------------------------------
    // Admitted orders: payload, events, record
    // ---------------------------------------------------------------------

    function testBuyPayloadIsGolden() public {
        _fund();
        _spotOrder(true, PX_40, SZ_5);

        bytes memory golden = bytes.concat(
            hex"01000001",
            hex"000000000000000000000000000000000000000000000000000000000000277b", // asset 10107
            hex"0000000000000000000000000000000000000000000000000000000000000001", // isBuy
            hex"00000000000000000000000000000000000000000000000000000000ee6b2800", // limitPx 40e8
            hex"000000000000000000000000000000000000000000000000000000001dcd6500", // sz 5e8
            hex"0000000000000000000000000000000000000000000000000000000000000000", // reduceOnly false
            hex"0000000000000000000000000000000000000000000000000000000000000003", // tif IOC
            hex"0000000000000000000000000000000000000000000000000000000000c0ffee" // cloid
        );
        assertEq(coreWriter.lastAction(), golden, "golden buy payload");
        assertEq(coreWriter.lastAction(), _expectedPayload(SPOT_INDEX, true, PX_40, SZ_5, CLOID), "builder agrees");
        assertEq(_writerCallCount(), 1, "one action");
    }

    function testSellPayloadIsGolden() public {
        _fund();
        _spotOrder(false, PX_40, SZ_5);

        bytes memory golden = bytes.concat(
            hex"01000001",
            hex"000000000000000000000000000000000000000000000000000000000000277b",
            hex"0000000000000000000000000000000000000000000000000000000000000000", // isBuy false
            hex"00000000000000000000000000000000000000000000000000000000ee6b2800",
            hex"000000000000000000000000000000000000000000000000000000001dcd6500",
            hex"0000000000000000000000000000000000000000000000000000000000000000",
            hex"0000000000000000000000000000000000000000000000000000000000000003",
            hex"0000000000000000000000000000000000000000000000000000000000c0ffee"
        );
        assertEq(coreWriter.lastAction(), golden, "golden sell payload");
        assertEq(_writerCallCount(), 1, "one action");
    }

    function testBuyEmitsEventsAndWritesPendingRecord() public {
        _fund();
        uint256 expectedCachedWad = 1_000e18 + 400e18; // 1000 USDC + 10 HYPE at 40
        bytes memory payload = _expectedPayload(SPOT_INDEX, true, PX_40, SZ_5, CLOID);
        uint64 expectedUntil = uint64(block.timestamp + DEFAULT_WINDOW);

        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreActionEnqueued(
            1,
            1,
            0,
            expectedUntil,
            expectedCachedWad,
            core.getL1BlockNumber(),
            uint64(block.number),
            1,
            keccak256(payload)
        );
        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreSpotOrderFuseEnter(address(spotFuse), SPOT_INDEX, SPOT_ASSET, true, PX_40, SZ_5, CLOID);
        _spotOrder(true, PX_40, SZ_5);

        PendingRecord memory record = _pending();
        assertEq(record.pendingUntil, expectedUntil, "pendingUntil = now + window");
        assertEq(record.enqueuedL1Block, core.getL1BlockNumber(), "enqueued L1 block");
        assertEq(record.enqueuedEvmBlock, uint64(block.number), "enqueued EVM block");
        assertEq(record.actionClass, 1, "action class Transfer (time-only record)");
        assertEq(record.actionId, 1, "action id 1 (limit order)");
        assertEq(record.effectKind, 0, "no balance effect to wait for");
        assertEq(record.payloadHash, keccak256(payload), "payload hash");
        assertEq(record.cachedValueWad, expectedCachedWad, "cached value = value before the order");
        assertEq(record.actionNonce, 1, "first action nonce");
        assertEq(record.lastOrderL1Block, core.getL1BlockNumber(), "lastOrderL1Block = current Core block");
        assertEq(_lastOrderL1Block(), 100, "Core block");
    }

    function testSellEmitsEventsAndWritesPendingRecord() public {
        _setUsdc(100e8);
        _setHype(10e8);
        uint256 expectedCachedWad = 100e18 + 400e18; // 100 USDC + 10 HYPE at 40
        bytes memory payload = _expectedPayload(SPOT_INDEX, false, PX_40, SZ_5, CLOID);
        uint64 expectedUntil = uint64(block.timestamp + DEFAULT_WINDOW);

        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreActionEnqueued(
            1,
            1,
            0,
            expectedUntil,
            expectedCachedWad,
            core.getL1BlockNumber(),
            uint64(block.number),
            1,
            keccak256(payload)
        );
        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreSpotOrderFuseEnter(address(spotFuse), SPOT_INDEX, SPOT_ASSET, false, PX_40, SZ_5, CLOID);
        _spotOrder(false, PX_40, SZ_5);

        PendingRecord memory record = _pending();
        assertEq(record.pendingUntil, expectedUntil, "pendingUntil = now + window");
        assertEq(record.actionClass, 1, "action class");
        assertEq(record.actionId, 1, "action id 1");
        assertEq(record.effectKind, 0, "no effect");
        assertEq(record.payloadHash, keccak256(payload), "payload hash");
        assertEq(record.cachedValueWad, expectedCachedWad, "cached value = value before the order");
        assertEq(record.lastOrderL1Block, core.getL1BlockNumber(), "lastOrderL1Block");
    }

    /// @dev While the record is open the market reports the snapshot, not the live Core value: the fill below moves the
    ///      live value to 990 USD, the market keeps 1000 USD.
    function testBalanceOfInWindowReturnsValueBeforeTheOrder() public {
        _fund();
        _setHype(0);
        _spotOrder(true, PX_40, SZ_5);

        // Core "fills" the buy at a worse price than 40: 790 USDC + 5 HYPE (200 USD) = 990 USD live.
        _setUsdc(790e8);
        _setHype(5e8);
        assertEq(_marketAssetsUsd6(), 1_000e6, "in the window the market reports the pre-order value");

        // Window passed and a later Core block: the live value is read again.
        vm.warp(block.timestamp + DEFAULT_WINDOW + 1);
        _nextCoreBlock();
        assertEq(_marketAssetsUsd6(), 990e6, "after settlement the live value");
    }

    function testOrderAfterWindowAndLaterCoreBlockIsAdmitted() public {
        _fund();
        _spotOrder(true, PX_40, SZ_5);

        vm.warp(block.timestamp + DEFAULT_WINDOW);
        _nextCoreBlock();
        _assertBuyAdmitted();
        assertEq(_pending().actionNonce, 2, "second record opened");
    }

    function testExactBalanceIsAdmitted() public {
        _setUsdc(USDC_FOR_BUY);
        _assertBuyAdmitted();
    }

    function testExactBaseBalanceSellIsAdmitted() public {
        _setHype(HYPE_FOR_SELL);
        uint256 callsBefore = _writerCallCount();
        _spotOrder(false, PX_40, SZ_5);
        assertEq(_writerCallCount(), callsBefore + 1, "sell sent one action");
    }

    // ---------------------------------------------------------------------
    // Refusals: stage 1 (pending, account, Core block)
    // ---------------------------------------------------------------------

    function testRefusesWhileTransferRecordIsOpen() public {
        _fund();
        _setTransferPendingRecord();
        bytes memory err = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            uint64(block.timestamp + 100)
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesWhileSpotRecordIsOpen() public {
        _fund();
        _spotOrder(true, PX_40, SZ_5);
        uint64 pendingUntil = _pending().pendingUntil;

        // A later Core block alone does not open the gate: the window has not passed.
        _nextCoreBlock();
        bytes memory err = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesWhenAccountNotActivated() public {
        _fund();
        core.setCoreUserExists(address(vault), false);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseAccountNotActivated.selector
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testSecondSpotOrderInSameCoreBlockIsRefused() public {
        _fund();
        _spotOrder(true, PX_40, SZ_5);
        // Drop the record so that only the Core-block counter is left to refuse.
        vm.store(address(vault), PENDING_SLOT, bytes32(0));
        assertFalse(_isPending(), "record dropped");

        bytes memory err = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, uint64(100));
        _assertBuyRefused(err);
        _assertSellRefused(err);

        _nextCoreBlock();
        _assertBuyAdmitted();
    }

    function testSpotAfterPerpInSameCoreBlockIsRefused() public {
        _fund();
        _applyGrants(_grants(), _words(_perpGrantWord()));
        _perpOrder(true, 40e8, 1e8, 1);
        assertEq(_writerCallCount(), 1, "perp order sent");

        bytes memory err = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, uint64(100));
        _assertBuyRefused(err);
        _assertSellRefused(err);

        _nextCoreBlock();
        _assertBuyAdmitted();
    }

    function testPerpAfterSpotInSameCoreBlockIsRefused() public {
        _fund();
        _applyGrants(_grants(), _words(_perpGrantWord()));
        _spotOrder(true, PX_40, SZ_5);
        vm.store(address(vault), PENDING_SLOT, bytes32(0));

        uint256 callsBefore = _writerCallCount();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, uint64(100)));
        _perpOrder(true, 40e8, 1e8, 1);
        assertEq(_writerCallCount(), callsBefore, "refused perp order sent no action");

        _nextCoreBlock();
        _perpOrder(true, 40e8, 1e8, 1);
        assertEq(_writerCallCount(), callsBefore + 1, "perp order in the next Core block");
    }

    // ---------------------------------------------------------------------
    // Refusals: stage 2 (pair grant, ranges, quote, token grants)
    // ---------------------------------------------------------------------

    function testRefusesPairNotGranted() public {
        _fund();
        _assertRefusedOn(_marketNotGranted(108), 108, true, PX_40, SZ_5, CLOID);
        _assertRefusedOn(_marketNotGranted(108), 108, false, PX_40, SZ_5, CLOID);

        SpotGrants memory grants = _grants();
        grants.market = false;
        _applyGrants(grants);
        _assertBuyRefused(_marketNotGranted(SPOT_INDEX));
        _assertSellRefused(_marketNotGranted(SPOT_INDEX));
    }

    function testRefusesDuplicatedPairGrant() public {
        _fund();
        bytes32 second = HyperCoreSpotSubstrateLib.encodeSpotMarket(SPOT_INDEX, 500e6, 50, 30);
        _applyGrants(_grants(), _words(second));
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateDuplicate.selector,
            second
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesMalformedPairGrant() public {
        _fund();
        bytes32 malformed = bytes32(
            uint256(HyperCoreSpotSubstrateLib.encodeSpotMarket(SPOT_INDEX, DEFAULT_MAX_NOTIONAL_USD6, 100, 60)) | 1
        );
        SpotGrants memory grants = _grants();
        grants.market = false;
        _applyGrants(grants, _words(malformed));
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector,
            malformed
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesSpotIndexOutOfSpotAssetRange() public {
        _fund();
        uint32[3] memory indices = [uint32(90000), uint32(90001), type(uint32).max];
        for (uint256 i; i < indices.length; ++i) {
            SpotGrants memory grants = _grants();
            grants.spotIndex = indices[i];
            _applyGrants(grants);
            bytes memory err = abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidSpotIndex.selector,
                indices[i]
            );
            _assertRefusedOn(err, indices[i], true, PX_40, SZ_5, CLOID);
            _assertRefusedOn(err, indices[i], false, PX_40, SZ_5, CLOID);
        }
    }

    function testRefusesZeroAndOversizedBand() public {
        _fund();
        uint16[3] memory bands = [uint16(0), uint16(501), type(uint16).max];
        for (uint256 i; i < bands.length; ++i) {
            SpotGrants memory grants = _grants();
            grants.bps = bands[i];
            _applyGrants(grants);
            bytes memory err = abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidPriceBand.selector,
                bands[i]
            );
            _assertBuyRefused(err);
            _assertSellRefused(err);
        }
    }

    function testRefusesWindowZeroAndOneButAdmitsTwo() public {
        _fund();
        for (uint32 window; window < 2; ++window) {
            SpotGrants memory grants = _grants();
            grants.windowSeconds = window;
            _applyGrants(grants);
            bytes memory err = abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidWindow.selector,
                window
            );
            _assertBuyRefused(err);
            _assertSellRefused(err);
        }

        SpotGrants memory minimal = _grants();
        minimal.windowSeconds = 2;
        _applyGrants(minimal);
        _assertBuyAdmitted();
        assertEq(_pending().pendingUntil, uint64(block.timestamp + 2), "window 2 is the minimum");
    }

    function testMaxWindowConstantIs600() public view {
        assertEq(spotFuse.MAX_WINDOW_SECONDS(), 600, "MAX_WINDOW_SECONDS");
    }

    function testAdmitsWindowAtTheCeilingForBuy() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.windowSeconds = 600;
        _applyGrants(grants);
        _assertBuyAdmitted();
        assertEq(_pending().pendingUntil, uint64(block.timestamp + 600), "window 600 is admitted");
    }

    function testAdmitsWindowAtTheCeilingForSell() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.windowSeconds = 600;
        _applyGrants(grants);
        uint256 callsBefore = _writerCallCount();
        _spotOrder(false, PX_40, SZ_5);
        assertEq(_writerCallCount(), callsBefore + 1, "admitted sell sent one CoreWriter action");
        assertEq(_pending().pendingUntil, uint64(block.timestamp + 600), "window 600 is admitted for a sell");
    }

    function testRefusesWindowAboveTheCeilingForBuy() public {
        _fund();
        uint32[2] memory windows = [uint32(601), type(uint32).max];
        for (uint256 i; i < windows.length; ++i) {
            SpotGrants memory grants = _grants();
            grants.windowSeconds = windows[i];
            _applyGrants(grants);
            _assertBuyRefused(
                abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidWindow.selector, windows[i])
            );
            assertEq(_pending().pendingUntil, 0, "refused order opened no pending record");
        }
    }

    function testRefusesWindowAboveTheCeilingForSell() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.windowSeconds = 601;
        _applyGrants(grants);
        _assertSellRefused(
            abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidWindow.selector, uint32(601))
        );
        assertEq(_pending().pendingUntil, 0, "refused order opened no pending record");
    }

    function testRefusesWhenPairInfoReadFails() public {
        _fund();
        bytes memory err = abi.encodeWithSelector(
            HyperCoreLib.HyperCorePrecompileFailed.selector,
            address(uint160(0x80B))
        );
        core.setFail(address(uint160(0x80B)), true);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesGrantedPairUnknownToCore() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.spotIndex = 108; // granted, but the mock (like Core for a missing pair) reverts on 0x80B
        _applyGrants(grants);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreLib.HyperCorePrecompileFailed.selector,
            address(uint160(0x80B))
        );
        _assertRefusedOn(err, 108, true, PX_40, SZ_5, CLOID);
        _assertRefusedOn(err, 108, false, PX_40, SZ_5, CLOID);
    }

    function testRefusesPairNotQuotedInUsdc() public {
        _fund();
        // Mainnet pair 207: HYPE quoted in token 268 (HyperCoreSpotRawFixtures.spotInfoMainnetPair207).
        core.setSpotInfo(
            SPOT_INDEX,
            HyperCoreMockState.SpotInfo({name: string(hex"32303700"), tokens: [uint64(150), uint64(268)]})
        );
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseQuoteNotUsdc.selector,
            SPOT_INDEX,
            uint64(268)
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesBaseTokenNotGranted() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.baseToken = false;
        _applyGrants(grants);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBaseTokenNotGranted.selector,
            HYPE_TOKEN
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesUsdcNotGranted() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.usdcToken = false;
        _applyGrants(grants);
        bytes memory err = abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseUsdcNotGranted.selector);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    // ---------------------------------------------------------------------
    // Refusals: stage 3 (order fields)
    // ---------------------------------------------------------------------

    function testRefusesZeroCloid() public {
        _fund();
        bytes memory err = abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseCloidRequired.selector);
        _assertRefused(err, true, PX_40, SZ_5, 0);
        _assertRefused(err, false, PX_40, SZ_5, 0);
        // The cloid is checked before the amounts.
        _assertRefused(err, true, 0, 0, 0);
    }

    function testRefusesZeroSizeAndZeroPrice() public {
        _fund();
        bytes memory err = abi.encodeWithSelector(HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseZeroAmount.selector);
        _assertRefused(err, true, PX_40, 0, CLOID);
        _assertRefused(err, false, PX_40, 0, CLOID);
        _assertRefused(err, true, 0, SZ_5, CLOID);
        _assertRefused(err, false, 0, SZ_5, CLOID);
    }

    function testRefusesSizeThatIsNotAMultipleOfTheLot() public {
        _fund();
        uint64[3] memory sizes = [SZ_5 + 1, SZ_5 - 1, uint64(1)];
        for (uint256 i; i < sizes.length; ++i) {
            bytes memory err = abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidLot.selector,
                sizes[i],
                HYPE_LOT
            );
            _assertRefused(err, true, PX_40, sizes[i], CLOID);
            _assertRefused(err, false, PX_40, sizes[i], CLOID);
        }
        // One lot is admitted: the check is a multiple, not a minimum above one lot.
        _assertBuyAdmitted();
    }

    // ---------------------------------------------------------------------
    // Refusals: free balance (stage 6)
    // ---------------------------------------------------------------------

    function testBuyRefusedWithoutUsdc() public {
        _setHype(10e8); // base token present, quote token absent
        _assertBuyRefused(_insufficient(USDC_TOKEN, 0, USDC_FOR_BUY));
    }

    function testBuyRefusedOneWeiShort() public {
        _setUsdc(USDC_FOR_BUY - 1);
        _assertBuyRefused(_insufficient(USDC_TOKEN, USDC_FOR_BUY - 1, USDC_FOR_BUY));
    }

    function testBuyCountsOnlyFreeUsdcNotHold() public {
        _setSpot(USDC_TOKEN, USDC_FOR_BUY, 1);
        _assertBuyRefused(_insufficient(USDC_TOKEN, USDC_FOR_BUY - 1, USDC_FOR_BUY));

        _setSpot(USDC_TOKEN, 1_000e8, 900e8);
        _assertBuyRefused(_insufficient(USDC_TOKEN, 100e8, USDC_FOR_BUY));
    }

    function testBuyWithHoldAboveTotalHasNoFreeBalance() public {
        _setSpot(USDC_TOKEN, 100e8, 500e8);
        _assertBuyRefused(_insufficient(USDC_TOKEN, 0, USDC_FOR_BUY));
    }

    function testSellRefusedWithoutBaseToken() public {
        _setUsdc(1_000e8); // quote present, base absent
        _assertSellRefused(_insufficient(HYPE_TOKEN, 0, HYPE_FOR_SELL));
    }

    function testSellRefusedOneWeiShort() public {
        _setHype(HYPE_FOR_SELL - 1);
        _assertSellRefused(_insufficient(HYPE_TOKEN, HYPE_FOR_SELL - 1, HYPE_FOR_SELL));
    }

    function testSellCountsOnlyFreeBaseNotHold() public {
        _setSpot(HYPE_TOKEN, 10e8, 6e8);
        _assertSellRefused(_insufficient(HYPE_TOKEN, 4e8, HYPE_FOR_SELL));

        _setSpot(HYPE_TOKEN, HYPE_FOR_SELL, 1);
        _assertSellRefused(_insufficient(HYPE_TOKEN, HYPE_FOR_SELL - 1, HYPE_FOR_SELL));
    }

    function testSellWithHoldAboveTotalHasNoFreeBalance() public {
        _setSpot(HYPE_TOKEN, 1e8, 9e8);
        _assertSellRefused(_insufficient(HYPE_TOKEN, 0, HYPE_FOR_SELL));
    }

    // ---------------------------------------------------------------------
    // Refusals: wiring (stage 7) and value snapshot
    // ---------------------------------------------------------------------

    function testRefusesWhenAnyFlowSelectorIsUnwired() public {
        _fund();
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _wireCapitalFlow();
            _unwireFlow(selectors[i]);
            // `deposit` is read first: its hook (even absent) is the reference the other five are compared with.
            bytes memory err = _notWiredRevertData(selectors[i], address(0));
            _assertBuyRefused(err);
            _assertSellRefused(err);
        }
        _wireCapitalFlow();
        _assertBuyAdmitted();
    }

    function testRefusesWhenFlowSelectorPointsAtAnotherHook() public {
        _fund();
        address other = address(new MarkerlessHook());
        _wireFlowTo(selectorOfMint(), other);
        // `deposit` still has the marker hook, so `mint` differs from it.
        bytes memory err = _notWiredRevertData(selectorOfMint(), other);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    function testRefusesWhenHookCarriesNoMarker() public {
        _fund();
        address notAHook = address(new MarkerlessHook());
        bytes4[6] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            _wireFlowTo(selectors[i], notAHook);
        }
        bytes memory err = _notWiredRevertData(selectors[0], notAHook);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    /// @dev The balance checks run before the wiring gate: an unwired vault with too little balance reports the balance.
    function testBalanceIsCheckedBeforeWiring() public {
        _unwireFlow(_flowSelectors()[0]);
        _assertBuyRefused(_insufficient(USDC_TOKEN, 0, USDC_FOR_BUY));
        _assertSellRefused(_insufficient(HYPE_TOKEN, 0, HYPE_FOR_SELL));
    }

    function testRefusesWhenNavJumpFloorIsNotGranted() public {
        _fund();
        SpotGrants memory grants = _grants();
        grants.navFloor = false;
        _applyGrants(grants);
        bytes memory err = abi.encodeWithSelector(HyperCoreValuationLib.HyperCoreNavJumpFloorNotConfigured.selector);
        _assertBuyRefused(err);
        _assertSellRefused(err);
    }

    // ---------------------------------------------------------------------
    // Non-HYPE base token and NAV jump breaker
    // ---------------------------------------------------------------------

    /// @dev Pair 108 = (token 151, USDC): `szDecimals` 4 (lot `1e4`) and `weiDecimals` 6, unlike HYPE (2 and 8) and
    ///      USDC (8 and 8), so any use of another token's decimals changes a required balance or a lot.
    function testNonHypeBaseTokenUsesItsOwnWeiAndSzDecimals() public {
        uint32 spotIndex = 108;
        uint64 token = 151;
        core.setTokenInfo(
            token,
            HyperCoreMockState.TokenInfo({
                name: "T151",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(whype),
                szDecimals: 4,
                weiDecimals: 6,
                evmExtraWeiDecimals: 0
            })
        );
        core.setSpotInfo(
            spotIndex,
            HyperCoreMockState.SpotInfo({name: string(hex"31303800"), tokens: [token, uint64(0)]})
        );
        SpotGrants memory grants = _grants();
        grants.baseToken = false;
        grants.market = false;
        grants.cap = false;
        bytes32[] memory extra = new bytes32[](3);
        extra[0] = HyperCoreSubstrateLib.encodeSpotToken(token, address(whype));
        extra[1] = HyperCoreSpotSubstrateLib.encodeSpotMarket(
            spotIndex,
            DEFAULT_MAX_NOTIONAL_USD6,
            DEFAULT_BAND_BPS,
            DEFAULT_WINDOW
        );
        extra[2] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(token, 200e6 - 1);
        _applyGrants(grants, extra);
        _setUsdc(1_000e8);

        // Lot of token 151 is 1e4 (HYPE would be 1e6).
        uint64 badSz = SZ_5 + 5e3;
        bytes memory lotErr = abi.encodeWithSelector(
            HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidLot.selector,
            badSz,
            uint64(1e4)
        );
        _assertRefusedOn(lotErr, spotIndex, true, PX_40, badSz, CLOID);
        _assertRefusedOn(lotErr, spotIndex, false, PX_40, badSz, CLOID);

        // Sell: 5 tokens need 5e6 Core wei (6 decimals; 8 decimals would need 5e8), one wei short is refused.
        _setSpot(token, 5e6 - 1, 0);
        _assertRefusedOn(_insufficient(token, 5e6 - 1, 5e6), spotIndex, false, PX_40, SZ_5, CLOID);

        // Buy: the cap value is computed from 6-decimal wei: (0 + 5e6) wei * 40 USD = 200e6 USD6 against a cap one short.
        _setSpot(token, 0, 0);
        _assertRefusedOn(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseBalanceCapExceeded.selector,
                token,
                200e6,
                uint128(200e6 - 1)
            ),
            spotIndex,
            true,
            PX_40,
            SZ_5,
            CLOID
        );

        // Admitted sell of one more lot than HYPE would allow (5e8 + 1e4 is no HYPE lot) with exactly its 6-decimal wei.
        _setSpot(token, 5_000_100, 0);
        uint64 lotSz = SZ_5 + 1e4;
        _spotOrder(spotIndex, false, PX_40, lotSz, CLOID);
        assertEq(
            coreWriter.lastAction(),
            _expectedPayload(spotIndex, false, PX_40, lotSz, CLOID),
            "payload of pair 108"
        );
        assertEq(_writerCallCount(), 1, "one action");

        // Admitted buy at exactly the cap once the cap is raised to the 6-decimal value.
        vm.warp(block.timestamp + DEFAULT_WINDOW);
        _nextCoreBlock();
        extra[2] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(token, 200e6);
        _applyGrants(grants, extra);
        _setSpot(token, 0, 0);
        _spotOrder(spotIndex, true, PX_40, SZ_5, CLOID);
        assertEq(coreWriter.lastAction(), _expectedPayload(spotIndex, true, PX_40, SZ_5, CLOID), "buy payload");
        assertEq(_writerCallCount(), 2, "two actions");
    }

    /// @dev The breaker runs in `enter` after the admission checks: a stored market-55 value of 100 USD against a live
    ///      value of 1400 USD (1000 USDC + 10 HYPE) is beyond the default 50 % and the explicit zero floor.
    function testBuyAndSellRefusedWhenNavJumpBreakerTrips() public {
        _setUsdc(100e8);
        _refresh();
        assertGt(vault.totalAssetsInMarket(MARKET_ID), 0, "non-zero stored market value");
        _fund();
        _setUsdc(1_000e8);

        bytes memory err = abi.encodeWithSelector(
            HyperCoreValuationLib.HyperCoreNavJumpExceeded.selector,
            uint256(100e18),
            uint256(1_400e18),
            uint256(5_000)
        );
        _assertBuyRefused(err);
        _assertSellRefused(err);
        assertFalse(_isPending(), "no pending record written");
    }

    function selectorOfMint() internal pure returns (bytes4) {
        return _flowSelectors()[2];
    }
}

/// @dev A contract with code but without the CapitalFlow marker.
contract MarkerlessHook {
    function run(bytes4) external {}
}
