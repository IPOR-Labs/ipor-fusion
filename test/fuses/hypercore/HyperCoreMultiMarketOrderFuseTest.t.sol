// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreCancelFuse} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreAssetIdLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreAssetIdLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {HyperCoreMultiMarketTestBase} from "./HyperCoreMultiMarketTestBase.sol";

/// @title HyperCoreMultiMarketOrderFuseTest
/// @notice Bare-mode (no hook on `execute`) order admission of `HyperCoreMultiMarketOrderFuse` with several markets
///         granted at once: native and HIP-3 together, two xyz markets plus one para market, per-market caps, the
///         one-order-per-Core-block gate and the transfer lock across markets, and the pinned differences from
///         `HyperCoreOrderFuse` (no single-market rule, no decoding of grants after the first match).
/// @dev Every order uses sizes that are multiples of every market's lot, so 1.0 of any asset is `ONE` (1e8). Prices are
///      in the 1e8 scale: `100e8` is $100. Marks: native 0 $40, xyz:NVDA $223.97, xyz:SOXL $143.64, para:TOTAL2 $100.
contract HyperCoreMultiMarketOrderFuseTest is HyperCoreMultiMarketTestBase {
    uint88 internal constant BIG_CAP = 1_000_000e6;
    uint8 internal constant TIF_GTC = 2;
    /// @dev 1.0 of any asset in the order size scale.
    uint64 internal constant ONE = 1e8;
    uint64 internal constant PX_100 = 100e8;
    uint64 internal constant PX_40 = 40e8;

    function _deployOrderFuse() internal override returns (address) {
        return address(new HyperCoreMultiMarketOrderFuse(MARKET_ID));
    }

    // ---------------------------------------------------------------------
    // Local helpers
    // ---------------------------------------------------------------------

    /// @dev Two xyz markets and one para market, equal per-order cap, xyz and para dexes enabled.
    function _grantTwoXyzAndPara(uint88 maxNotionalUsd6_) internal {
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = _plainGrant(XYZ_NVDA_ASSET, maxNotionalUsd6_);
        grants[1] = _plainGrant(XYZ_SOXL_ASSET, maxNotionalUsd6_);
        grants[2] = _plainGrant(PARA_TOTAL2_ASSET, maxNotionalUsd6_);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));
    }

    /// @dev Native 0, xyz:NVDA and para:TOTAL2 granted together.
    function _grantMixed(uint88 maxNotionalUsd6_) internal {
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = _plainGrant(NATIVE_0, maxNotionalUsd6_);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, maxNotionalUsd6_);
        grants[2] = _plainGrant(PARA_TOTAL2_ASSET, maxNotionalUsd6_);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));
    }

    /// @dev Position units (`szi`) that make 1.0 of the asset: `1e8 / lot`.
    function _szi(uint32 asset_) internal pure returns (int64) {
        if (asset_ == NATIVE_0) return 100_000; // szDecimals 5
        if (asset_ == NATIVE_1) return 10_000; // szDecimals 4
        if (asset_ == XYZ_SOXL_ASSET) return 100; // szDecimals 2
        return 1_000; // szDecimals 3 (NVDA, TOTAL2)
    }

    function _readIndex(uint32 asset_) internal pure returns (uint32) {
        return HyperCoreAssetIdLib.readIndexOf(asset_);
    }

    /// @dev Moves Core to the next L1 block, sends the order and checks exactly one new action with the exact payload.
    function _assertAdmitted(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal {
        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        _order(asset_, isBuy_, limitPx_, sz_, reduceOnly_, TIF_GTC, cloid_);
        assertEq(_coreWriterCallCount(), callsBefore + 1, "admitted order sent one CoreWriter action");
        assertEq(
            _lastOrderPayload(),
            _expectedOrderPayload(asset_, isBuy_, limitPx_, sz_, reduceOnly_, TIF_GTC, cloid_),
            "payload carries the ordered action asset"
        );
        assertEq(_lastOrderL1Block(), core.getL1BlockNumber(), "rate limit recorded for the current Core block");
    }

    /// @dev Expects `err_` and checks that the rejected order left no CoreWriter action behind.
    function _assertRejected(
        bytes memory err_,
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal {
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(err_);
        _order(asset_, isBuy_, limitPx_, sz_, reduceOnly_, TIF_GTC, cloid_);
        assertEq(_coreWriterCallCount(), callsBefore, "rejected order sent no CoreWriter action");
    }

    function _notGranted(uint32 asset_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseMarketNotGranted.selector,
                asset_
            );
    }

    function _exceedsMax(uint256 notionalUsd6_, uint88 capUsd6_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseExceedsMaxNotional.selector,
                notionalUsd6_,
                capUsd6_
            );
    }

    function _positionCapExceeded(
        uint32 asset_,
        uint256 notionalUsd6_,
        uint256 capUsd6_
    ) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFusePositionCapExceeded.selector,
                asset_,
                notionalUsd6_,
                capUsd6_
            );
    }

    function _addOldOrderFuse() internal returns (address oldFuse) {
        oldFuse = address(new HyperCoreOrderFuse(MARKET_ID));
        address[] memory fuses = new address[](1);
        fuses[0] = oldFuse;
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
    }

    /// @dev A PerpMarket substrate whose low bits are not zero: `decodePerpMarket` reverts `HyperCoreInvalidSubstrate`.
    function _malformedPerpMarket() internal pure returns (bytes32) {
        return bytes32(uint256(HyperCoreSubstrateLib.encodePerpMarket(PARA_TOTAL2_ASSET, 1e6, false)) | 1);
    }

    // ---------------------------------------------------------------------
    // K1, K2: several markets at once
    // ---------------------------------------------------------------------

    function testAdmitsOrdersOnTwoXyzMarketsAndOneParaMarket() public {
        _grantTwoXyzAndPara(BIG_CAP);

        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 1);
        uint64 block1 = core.getL1BlockNumber();
        _assertAdmitted(XYZ_SOXL_ASSET, true, PX_100, ONE, false, 2);
        _assertAdmitted(PARA_TOTAL2_ASSET, false, PX_100, ONE, false, 3);
        assertEq(_coreWriterCallCount(), 3, "one action per order");
        assertEq(core.getL1BlockNumber(), block1 + 2, "three consecutive Core blocks");

        // Positions on two dexes at once: xyz holds two markets, para holds one.
        _setPosition(XYZ_NVDA_INDEX, _szi(XYZ_NVDA_ASSET));
        _setPosition(XYZ_SOXL_INDEX, _szi(XYZ_SOXL_ASSET));
        _setPosition(PARA_TOTAL2_INDEX, -_szi(PARA_TOTAL2_ASSET));
        _setDexEquity(XYZ_DEX, 1_000e6);
        _setDexEquity(PARA_DEX, 500e6);
        _settleAndRefresh();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_500e6, "both dexes valued with positions on three markets");

        // The vault keeps trading every market while it holds positions on all of them.
        _assertAdmitted(XYZ_NVDA_ASSET, false, PX_100, ONE, true, 4);
        _assertAdmitted(PARA_TOTAL2_ASSET, true, PX_100, ONE, true, 5);
    }

    function testAdmitsNativeAndHip3MarketsGrantedTogether() public {
        _grantMixed(BIG_CAP);
        uint32[3] memory assets = [NATIVE_0, XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET];

        for (uint256 i; i < assets.length; ++i) {
            uint32 asset = assets[i];
            uint128 cloid = uint128(10 * (i + 1));
            // Open long, then close with a reduce-only sell. The sell limit is at least the mark.
            _assertAdmitted(asset, true, PX_100, ONE, false, cloid);
            _setPosition(_readIndex(asset), _szi(asset));
            _assertAdmitted(asset, false, PX_100, ONE, true, cloid + 1);
            _setPosition(_readIndex(asset), 0);
        }
        assertEq(_coreWriterCallCount(), 6, "open and close on each of three markets");
    }

    function testOldOrderFuseRejectsTheSameGrants() public {
        _grantMixed(BIG_CAP);
        address oldFuse = _addOldOrderFuse();
        uint32[3] memory assets = [NATIVE_0, XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET];

        for (uint256 i; i < assets.length; ++i) {
            _nextCoreBlock();
            uint256 callsBefore = _coreWriterCallCount();
            vm.expectRevert(
                abi.encodeWithSelector(HyperCoreOrderFuse.HyperCoreOrderFuseSingleMarketRequired.selector, 3)
            );
            _orderVia(oldFuse, assets[i], true, PX_100, ONE, false, TIF_GTC, uint128(i + 1));
            assertEq(_coreWriterCallCount(), callsBefore, "old fuse sent no action");

            _assertAdmitted(assets[i], true, PX_100, ONE, false, uint128(100 + i));
        }
    }

    // ---------------------------------------------------------------------
    // K4: non-granted markets
    // ---------------------------------------------------------------------

    function testRejectsNonGrantedHip3Market() public {
        // Dexes xyz and para are enabled; only NVDA and native 0 are granted.
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = _plainGrant(NATIVE_0, BIG_CAP);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));

        _nextCoreBlock();
        // Same dex as a granted market, and a market of another enabled dex.
        _assertRejected(_notGranted(XYZ_SOXL_ASSET), XYZ_SOXL_ASSET, true, PX_100, ONE, false, 1);
        _assertRejected(_notGranted(PARA_TOTAL2_ASSET), PARA_TOTAL2_ASSET, true, PX_100, ONE, false, 2);
        // A reduce-only order is not exempt.
        _assertRejected(_notGranted(XYZ_SOXL_ASSET), XYZ_SOXL_ASSET, false, PX_100, ONE, true, 3);

        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 4);
    }

    function testRejectsNonGrantedNativeMarket() public {
        // HIP-3 markets are granted; native 0 is granted, native 1 is not.
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = _plainGrant(NATIVE_0, BIG_CAP);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        grants[2] = _plainGrant(PARA_TOTAL2_ASSET, BIG_CAP);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));

        _nextCoreBlock();
        _assertRejected(_notGranted(NATIVE_1), NATIVE_1, true, PX_100, ONE, false, 1);
        _assertRejected(_notGranted(NATIVE_1), NATIVE_1, false, PX_100, ONE, true, 2);

        // Only HIP-3 granted: native 0 (always-enabled dex) is rejected by the grant, not by the dex.
        MarketGrant[] memory hip3Only = new MarketGrant[](1);
        hip3Only[0] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        _grant(hip3Only, XYZ_DEX_BITMAP, new bytes32[](0));
        _assertRejected(_notGranted(NATIVE_0), NATIVE_0, true, PX_100, ONE, false, 3);

        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 4);
    }

    // ---------------------------------------------------------------------
    // K5: caps per market
    // ---------------------------------------------------------------------

    function testPerOrderCapIsReadFromTheGrantOfTheOrderedMarket() public {
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = _plainGrant(NATIVE_0, 50e6);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, 500e6);
        grants[2] = _plainGrant(PARA_TOTAL2_ASSET, 150e6);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));

        _nextCoreBlock();
        // $100 notional: above native's cap, below the others.
        _assertRejected(_exceedsMax(100e6, 50e6), NATIVE_0, true, PX_100, ONE, false, 1);
        // $200 notional: above para's cap, below NVDA's.
        _assertRejected(_exceedsMax(200e6, 150e6), PARA_TOTAL2_ASSET, true, 200e8, ONE, false, 2);
        // A buy of 1.0 NVDA at $450 is below its own cap of $500 and would be above the other two.
        _assertAdmitted(XYZ_NVDA_ASSET, true, 450e8, ONE, false, 3);
        _assertAdmitted(PARA_TOTAL2_ASSET, true, PX_100, ONE, false, 4);
        // Native admitted at the notional its own cap allows.
        _assertAdmitted(NATIVE_0, true, 40e8, ONE, false, 5);
    }

    function testPositionCapIsEnforcedPerMarketIndependently() public {
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = MarketGrant(NATIVE_0, BIG_CAP, false, true, 150e6);
        grants[1] = MarketGrant(XYZ_NVDA_ASSET, BIG_CAP, false, true, 250e6);
        grants[2] = MarketGrant(XYZ_SOXL_ASSET, BIG_CAP, false, true, 150e6);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));
        _setPosition(NATIVE_0, _szi(NATIVE_0));
        _setPosition(XYZ_NVDA_INDEX, _szi(XYZ_NVDA_ASSET));
        _setPosition(XYZ_SOXL_INDEX, _szi(XYZ_SOXL_ASSET));

        _nextCoreBlock();
        // Each market holds 1.0; a buy of 1.0 at $100 leaves $200 of notional.
        _assertRejected(_positionCapExceeded(NATIVE_0, 200e6, 150e6), NATIVE_0, true, PX_100, ONE, false, 1);
        _assertRejected(
            _positionCapExceeded(XYZ_SOXL_ASSET, 200e6, 150e6),
            XYZ_SOXL_ASSET,
            true,
            PX_100,
            ONE,
            false,
            2
        );
        // At $150 the same order on NVDA leaves $300 against its $250 cap.
        _assertRejected(_positionCapExceeded(XYZ_NVDA_ASSET, 300e6, 250e6), XYZ_NVDA_ASSET, true, 150e8, ONE, false, 3);

        // The same $200 notional passes on NVDA, whose own cap is higher.
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 4);
        // Exactly at the cap passes: 1.5 native at $100 is $150.
        _assertAdmitted(NATIVE_0, true, PX_100, ONE / 2, false, 5);
    }

    function testPositionCapReadsPositionForNativeAndPosition2ForHip3() public {
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = MarketGrant(NATIVE_0, BIG_CAP, false, true, BIG_CAP);
        grants[1] = MarketGrant(XYZ_NVDA_ASSET, BIG_CAP, false, true, BIG_CAP);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));

        // The mock cannot tell the two precompiles apart, so a forced failure shows which one is read.
        core.setFail(HyperCoreLib.POSITION2_PRECOMPILE, true);
        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 1);
        _assertRejected(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, HyperCoreLib.POSITION2_PRECOMPILE),
            XYZ_NVDA_ASSET,
            true,
            PX_100,
            ONE,
            false,
            2
        );
        core.setFail(HyperCoreLib.POSITION2_PRECOMPILE, false);

        core.setFail(HyperCoreLib.POSITION_PRECOMPILE, true);
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 3);
        _assertRejected(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, HyperCoreLib.POSITION_PRECOMPILE),
            NATIVE_0,
            true,
            PX_100,
            ONE,
            false,
            4
        );
        core.setFail(HyperCoreLib.POSITION_PRECOMPILE, false);
    }

    function testReducingOrderPassesOnACappedMarket() public {
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = MarketGrant(NATIVE_0, BIG_CAP, false, true, 100e6);
        grants[1] = MarketGrant(XYZ_NVDA_ASSET, BIG_CAP, false, true, 100e6);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));
        // Both positions are far above their $100 caps: native short 2.0, NVDA long 2.0.
        _setPosition(NATIVE_0, -2 * _szi(NATIVE_0));
        _setPosition(XYZ_NVDA_INDEX, 2 * _szi(XYZ_NVDA_ASSET));

        _nextCoreBlock();
        // Orders that grow |size| are rejected on both markets.
        _assertRejected(_positionCapExceeded(NATIVE_0, 300e6, 100e6), NATIVE_0, false, PX_100, ONE, false, 1);
        _assertRejected(
            _positionCapExceeded(XYZ_NVDA_ASSET, 300e6, 100e6),
            XYZ_NVDA_ASSET,
            true,
            PX_100,
            ONE,
            false,
            2
        );

        // Orders that shrink |size| pass, even without the reduce-only flag.
        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 3);
        _assertAdmitted(XYZ_NVDA_ASSET, false, PX_100, ONE, false, 4);
    }

    function testReduceOnlyLargerThanPerOrderCapNeedsSeveralOrders() public {
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = _plainGrant(NATIVE_0, 50e6);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, 300e6);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));
        _setPosition(NATIVE_0, 3 * _szi(NATIVE_0));
        _setPosition(XYZ_NVDA_INDEX, 3 * _szi(XYZ_NVDA_ASSET));

        _nextCoreBlock();
        // A reduce-only close of 2.0 is still bound by the per-order cap. Sells are admitted at max(limit, mark):
        // native $40 -> 2 x 40 = 80; NVDA mark $223.97 -> 2 x 223.97 = 447.94.
        _assertRejected(_exceedsMax(80e6, 50e6), NATIVE_0, false, PX_40, 2 * ONE, true, 1);
        _assertRejected(_exceedsMax(447_940_000, 300e6), XYZ_NVDA_ASSET, false, PX_100, 2 * ONE, true, 2);

        // Closing 3.0 in pieces of 1.0, one per Core block, works on both markets.
        for (uint128 i; i < 3; ++i) {
            _assertAdmitted(NATIVE_0, false, PX_40, ONE, true, 10 + i);
            _assertAdmitted(XYZ_NVDA_ASSET, false, PX_100, ONE, true, 20 + i);
        }
    }

    function testReduceOnlyRequiredAppliesPerMarket() public {
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = MarketGrant(NATIVE_0, BIG_CAP, true, false, 0);
        grants[1] = MarketGrant(XYZ_NVDA_ASSET, BIG_CAP, false, false, 0);
        grants[2] = MarketGrant(PARA_TOTAL2_ASSET, BIG_CAP, true, false, 0);
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));
        bytes memory required = abi.encodeWithSelector(
            HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseReduceOnlyRequired.selector
        );

        _nextCoreBlock();
        _assertRejected(required, NATIVE_0, true, PX_100, ONE, false, 1);
        _assertRejected(required, PARA_TOTAL2_ASSET, true, PX_100, ONE, false, 2);

        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 3);
        _assertAdmitted(NATIVE_0, false, PX_100, ONE, true, 4);
        _assertAdmitted(PARA_TOTAL2_ASSET, false, PX_100, ONE, true, 5);
    }

    // ---------------------------------------------------------------------
    // K7: rate limit, transfer lock, cancels, dex gates
    // ---------------------------------------------------------------------

    function testOrderOnSecondMarketInSameCoreBlockIsRateLimited() public {
        _grantMixed(BIG_CAP);
        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 1);
        uint64 block1 = core.getL1BlockNumber();
        bytes memory rateLimited = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreOrderRateLimited.selector,
            block1
        );

        // Another market in the same Core block is refused: the gate is per vault, not per market.
        _assertRejected(rateLimited, XYZ_NVDA_ASSET, true, PX_100, ONE, false, 2);
        _assertRejected(rateLimited, PARA_TOTAL2_ASSET, true, PX_100, ONE, false, 3);

        // Two orders on two markets in one execute: the second hits the gate set by the first.
        _nextCoreBlock();
        block1 = core.getL1BlockNumber();
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = FuseAction({
            fuse: orderFuse,
            data: _orderCalldata(XYZ_NVDA_ASSET, true, PX_100, ONE, false, TIF_GTC, 4)
        });
        actions[1] = FuseAction({
            fuse: orderFuse,
            data: _orderCalldata(PARA_TOTAL2_ASSET, true, PX_100, ONE, false, TIF_GTC, 5)
        });
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, block1));
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
        assertEq(_coreWriterCallCount(), callsBefore, "the whole execute was rolled back");

        // A later block admits the next market.
        _assertAdmitted(PARA_TOTAL2_ASSET, true, PX_100, ONE, false, 6);
    }

    function testPendingTransferBlocksOrdersOnEveryGrantedMarket() public {
        _grantMixed(BIG_CAP);
        uint32[3] memory assets = [NATIVE_0, XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET];
        _nextCoreBlock();
        _setPendingTransferRecord();
        bytes memory pending = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            _pendingUntil()
        );

        for (uint256 i; i < assets.length; ++i) {
            _assertRejected(pending, assets[i], true, PX_100, ONE, false, uint128(i + 1));
            // De-risking is allowed in the window only against a position (IL-9778): with none held, the
            // reduce-only order is refused with the new error instead of `HyperCoreActionPending`.
            _assertRejected(
                abi.encodeWithSelector(
                    HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFusePendingReductionNoPosition.selector,
                    assets[i]
                ),
                assets[i],
                false,
                PX_100,
                ONE,
                true,
                uint128(i + 11)
            );
        }

        vm.store(address(vault), PENDING_SLOT, bytes32(0));
        assertFalse(_isPending(), "record removed");
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 21);
    }

    function testCancelOnOneMarketWhileHoldingAPositionOnAnother() public {
        _grantTwoXyzAndPara(BIG_CAP);
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 7);
        uint64 orderBlock = _lastOrderL1Block();
        _setPosition(PARA_TOTAL2_INDEX, _szi(PARA_TOTAL2_ASSET));

        // Cancel the resting NVDA order in the same Core block: cancels are not rate limited.
        uint256 callsBefore = _coreWriterCallCount();
        _cancelByCloid(XYZ_NVDA_ASSET, 7);
        assertEq(_coreWriterCallCount(), callsBefore + 1, "cancel sent one action");
        assertEq(_lastOrderPayload(), HyperCoreLib.encodeCancelByCloid(XYZ_NVDA_ASSET, 7), "cancel payload");
        assertEq(_lastOrderL1Block(), orderBlock, "a cancel does not touch the order gate");

        // The market holding the position can be cancelled on too.
        _cancelByOid(PARA_TOTAL2_ASSET, 55);
        assertEq(_lastOrderPayload(), HyperCoreLib.encodeCancelByOid(PARA_TOTAL2_ASSET, 55), "oid cancel payload");

        // A market that is not granted cannot be cancelled on.
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreCancelFuse.HyperCoreCancelFuseMarketNotGranted.selector, NATIVE_1)
        );
        _cancelByCloid(NATIVE_1, 9);

        // Orders still work on the market that holds the position, one block later.
        _assertAdmitted(PARA_TOTAL2_ASSET, false, PX_100, ONE, true, 8);
    }

    function testDisabledDexRejectsItsMarketWhileOtherDexTrades() public {
        // Para is granted, but only the xyz dex is enabled.
        MarketGrant[] memory grants = new MarketGrant[](3);
        grants[0] = _plainGrant(NATIVE_0, BIG_CAP);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        grants[2] = _plainGrant(PARA_TOTAL2_ASSET, BIG_CAP);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));

        _nextCoreBlock();
        _assertRejected(
            abi.encodeWithSelector(
                HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFusePerpDexNotConfigured.selector,
                PARA_DEX
            ),
            PARA_TOTAL2_ASSET,
            true,
            PX_100,
            ONE,
            false,
            1
        );

        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 2);
        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 3);
    }

    function testEquityReadFailureOfOneEnabledDexStopsOrdersOnOtherDexes() public {
        _grantMixed(BIG_CAP);
        core.setAccountMarginSummaryFail(PARA_DEX, true);

        // The order itself is admitted, but the refresh after `execute` reads equity of every enabled dex.
        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreLib.HyperCorePrecompileFailed.selector,
                HyperCoreLib.ACCOUNT_MARGIN_SUMMARY_PRECOMPILE
            )
        );
        _order(XYZ_NVDA_ASSET, true, PX_100, ONE, false, TIF_GTC, 1);
        assertEq(_coreWriterCallCount(), callsBefore, "reverted order left no action");
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreLib.HyperCorePrecompileFailed.selector,
                HyperCoreLib.ACCOUNT_MARGIN_SUMMARY_PRECOMPILE
            )
        );
        _order(NATIVE_0, true, PX_100, ONE, false, TIF_GTC, 2);

        core.setAccountMarginSummaryFail(PARA_DEX, false);
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 3);
    }

    // ---------------------------------------------------------------------
    // Negative equity of one dex (IL-8904): netting and the freeze of de-risking on healthy dexes
    // ---------------------------------------------------------------------

    /// @dev Expected market 55 value in WAD: spot USDC (8 wei decimals) plus signed perp equity (6 decimals), both at
    ///      the fixed $1 oracle price (8 decimals), scaled to 18 decimals.
    function _expectedNetWad(uint64 spotWei_, int256 perpEquityUsd6_) internal pure returns (int256) {
        int256 spotWad = (int256(uint256(spotWei_)) * 1e8 * 1e18) / 1e16;
        int256 perpWad = (perpEquityUsd6_ * 1e8 * 1e18) / 1e14;
        return spotWad + perpWad;
    }

    /// @dev Pin: xyz equity is negative, para is positive and holds a live position. The negative dex is netted
    ///      against the rest, so the refreshed market 55 value is spot + para - xyz.
    function testNegativeDexEquityIsNettedAgainstSpotAndOtherDexes() public {
        _grantTwoXyzAndPara(BIG_CAP);
        _setPosition(PARA_TOTAL2_INDEX, _szi(PARA_TOTAL2_ASSET));
        uint64 spotWei = 50e8; // S = $50
        int64 xyzEquity = -60e6; // -X = -$60
        int64 paraEquity = 30e6; // Y = $30
        _setSpotUsdc(spotWei);
        _setDexEquity(XYZ_DEX, xyzEquity);
        _setDexEquity(PARA_DEX, paraEquity);

        _refresh();

        int256 expected = _expectedNetWad(spotWei, int256(xyzEquity) + int256(paraEquity));
        assertEq(expected, 20e18, "S + Y - X = 50 + 30 - 60 = $20");
        assertEq(
            vault.totalAssetsInMarket(MARKET_ID),
            uint256(expected) / 1e12,
            "negative dex netted into market 55 (stored in 6-decimal vault asset units)"
        );
    }

    /// @dev Pin: X > S + Y. The aggregate is negative, so `execute` freezes even for a reduce-only order on the
    ///      healthy para dex and for a cancel on para, because every `execute` refreshes market 55. Equities are set
    ///      before any refresh, so the stored value is zero and the NAV-jump breaker cannot fire first.
    function testNegativeAggregateFreezesReduceOnlyOrderAndCancelOnHealthyDex() public {
        _grantTwoXyzAndPara(BIG_CAP);
        _setPosition(PARA_TOTAL2_INDEX, _szi(PARA_TOTAL2_ASSET));
        uint64 spotWei = 50e8; // S = $50
        _setSpotUsdc(spotWei);
        _setDexEquity(PARA_DEX, 30e6); // Y = $30
        _setDexEquity(XYZ_DEX, -100e6); // -X = -$100

        int256 expected = _expectedNetWad(spotWei, int256(-100e6) + int256(30e6));
        assertEq(expected, -20e18, "S + Y - X = 50 + 30 - 100 = -$20");
        bytes memory err = abi.encodeWithSelector(HyperCoreValuationLib.HyperCoreNegativeBalance.selector, expected);

        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(err);
        _order(PARA_TOTAL2_ASSET, false, PX_100, ONE, true, TIF_GTC, 1);
        assertEq(_coreWriterCallCount(), callsBefore, "frozen reduce-only order left no action");

        vm.expectRevert(err);
        _cancelByCloid(PARA_TOTAL2_ASSET, 1);
        assertEq(_coreWriterCallCount(), callsBefore, "frozen cancel left no action");

        // xyz equity back at zero: the aggregate is $80 and the reduce-only order is admitted.
        _setDexEquity(XYZ_DEX, 0);
        _assertAdmitted(PARA_TOTAL2_ASSET, false, PX_100, ONE, true, 2);
        assertEq(
            vault.totalAssetsInMarket(MARKET_ID),
            uint256(_expectedNetWad(spotWei, int256(30e6))) / 1e12,
            "market 55 refreshed after execute"
        );
    }

    // ---------------------------------------------------------------------
    // DA-2: grants are decoded only up to the first match
    // ---------------------------------------------------------------------

    function testDuplicatePerpMarketGrantFirstMatchWins() public {
        // First grant caps NVDA at $100, the second at $500.
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = _plainGrant(XYZ_NVDA_ASSET, 100e6);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, 500e6);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));
        _nextCoreBlock();
        _assertRejected(_exceedsMax(200e6, 100e6), XYZ_NVDA_ASSET, true, 200e8, ONE, false, 1);
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 2);

        // Swapped order: the $500 grant is first and wins.
        grants[0] = _plainGrant(XYZ_NVDA_ASSET, 500e6);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, 100e6);
        _grant(grants, XYZ_DEX_BITMAP, new bytes32[](0));
        _assertAdmitted(XYZ_NVDA_ASSET, true, 200e8, ONE, false, 3);
    }

    /// @dev Mixed grants (native and HIP-3) with a malformed PerpMarket substrate after them: the order on a granted
    ///      market is admitted because decoding stops at the first match. An order on a market that is not granted
    ///      scans the whole list and reaches the malformed substrate.
    function testMalformedTrailingPerpMarketGrantDoesNotBlockTheOrder() public {
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = _plainGrant(NATIVE_0, BIG_CAP);
        grants[1] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = _malformedPerpMarket();
        _grant(grants, XYZ_DEX_BITMAP, extra);

        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 1);
        _assertAdmitted(XYZ_NVDA_ASSET, true, PX_100, ONE, false, 2);

        _nextCoreBlock();
        _assertRejected(
            abi.encodeWithSelector(HyperCoreSubstrateLib.HyperCoreInvalidSubstrate.selector, extra[0]),
            NATIVE_1,
            true,
            PX_100,
            ONE,
            false,
            3
        );
    }

    /// @dev Native-only grants with the same malformed trailing grant. The old fuse decodes every PerpMarket
    ///      substrate for its single-market rule and reverts; the new fuse admits the order.
    function testMalformedTrailingPerpMarketGrantWithNativeOnlyGrants() public {
        MarketGrant[] memory grants = new MarketGrant[](2);
        grants[0] = _plainGrant(NATIVE_0, BIG_CAP);
        grants[1] = _plainGrant(NATIVE_1, BIG_CAP);
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = _malformedPerpMarket();
        _grant(grants, 0, extra);
        address oldFuse = _addOldOrderFuse();

        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSubstrateLib.HyperCoreInvalidSubstrate.selector, extra[0]));
        _orderVia(oldFuse, NATIVE_0, true, PX_100, ONE, false, TIF_GTC, 1);
        assertEq(_coreWriterCallCount(), callsBefore, "old fuse sent no action");

        _assertAdmitted(NATIVE_0, true, PX_100, ONE, false, 2);
        _assertAdmitted(NATIVE_1, true, PX_100, ONE, false, 3);
    }
}
