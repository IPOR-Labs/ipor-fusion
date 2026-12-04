// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreAssetIdLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreAssetIdLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCoreTestHelper} from "./HyperCoreTestHelper.sol";
import {HyperCoreMultiMarketTestBase} from "./HyperCoreMultiMarketTestBase.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title HyperCoreOrderAdmissionParityBase
/// @notice One test per admission check that both order fuses share, run in bare-hook mode on every grant shape that
///         both fuses allow: one native market; two native markets; one HIP-3 market on xyz; one HIP-3 market on para.
///         Expected revert data comes from the virtual selector table, the event from `_enterEventTopic()`.
/// @dev A concrete suite supplies the fuse (`_deployOrderFuse`) and the table. When a test fails on the existing
///      `HyperCoreOrderFuse`, the test is wrong (that fuse is the reference), not the fuse.
abstract contract HyperCoreOrderAdmissionParityBase is HyperCoreMultiMarketTestBase {
    /// @dev Custom-error selectors of the order fuse under test. Argument layouts are the same in both fuses.
    struct OrderFuseErrorSelectors {
        bytes4 accountNotActivated; // ()
        bytes4 marketNotGranted; // (uint32 asset)
        bytes4 unsupportedPerpDex; // (uint32 dex)
        bytes4 perpDexNotConfigured; // (uint32 dex)
        bytes4 invalidTif; // (uint8 tif)
        bytes4 cloidRequired; // ()
        bytes4 zeroAmount; // ()
        bytes4 invalidLot; // (uint64 sz, uint64 lot)
        bytes4 exceedsMaxNotional; // (uint256 notionalUsd6, uint88 maxNotionalUsd6)
        bytes4 positionCapExceeded; // (uint32 asset, uint256 positionNotionalUsd6, uint256 capUsd6)
        bytes4 markPriceUnavailable; // (uint32 readIndex)
        bytes4 reduceOnlyRequired; // ()
    }

    uint8 internal constant SHAPE_COUNT = 4;
    uint88 internal constant BIG_CAP = 1_000_000e6;
    uint8 internal constant TIF_GTC = 2;

    function _errorSelectors() internal pure virtual returns (OrderFuseErrorSelectors memory);

    /// @notice topic0 of the order fuse's enter event.
    function _enterEventTopic() internal pure virtual returns (bytes32);

    /// @notice Expected non-indexed event data. Default: the layout of `HyperCoreOrderFuseEnter`
    ///         `(address version, asset, isBuy, limitPx, sz, reduceOnly, tif, cloid)`; override when a fuse differs.
    function _enterEventData(
        address fuse_,
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal view virtual returns (bytes memory) {
        return abi.encode(fuse_, asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_);
    }

    function setUp() public virtual override {
        super.setUp();
        assertFalse(_useRealHooks(), "parity suite runs in bare mode");
    }

    // ---------------------------------------------------------------------
    // Shapes and market tables
    // ---------------------------------------------------------------------

    function _tradeAsset(uint8 shape_) internal pure returns (uint32) {
        if (shape_ == 0) return NATIVE_0;
        if (shape_ == 1) return NATIVE_1;
        if (shape_ == 2) return XYZ_NVDA_ASSET;
        return PARA_TOTAL2_ASSET;
    }

    /// @dev Lot size of the traded market from its metadata (`10^(8 - szDecimals)`): 5 / 4 / 3 / 3 decimals.
    function _lot(uint32 asset_) internal pure returns (uint64) {
        if (asset_ == NATIVE_0) return 1_000;
        if (asset_ == NATIVE_1) return 10_000;
        return 100_000;
    }

    /// @dev Position units (`szi`) that make 1.0 of the asset.
    function _unit(uint32 asset_) internal pure returns (uint64) {
        return uint64(1e8 / _lot(asset_));
    }

    /// @dev Mark price of the market in USD with 6 decimals, that is the notional of a 1.0 sell admitted at the mark.
    function _markUsd6(uint32 asset_) internal pure returns (uint256) {
        if (asset_ == NATIVE_0) return 40e6;
        if (asset_ == NATIVE_1) return 200e6;
        if (asset_ == XYZ_NVDA_ASSET) return 223_970_000;
        return 100e6;
    }

    function _readIndex(uint32 asset_) internal pure returns (uint32) {
        return HyperCoreAssetIdLib.readIndexOf(asset_);
    }

    function _isNative(uint32 asset_) internal pure returns (bool) {
        return HyperCoreAssetIdLib.isNativePerpAsset(asset_);
    }

    /// @dev Grants the shape's markets with the same per-order cap, reduce-only flag and position cap on each.
    ///      A position cap of zero means "no `PerpPositionCap` granted"; use `_applyShapeWithCap` for an explicit cap.
    function _applyShape(
        uint8 shape_,
        uint88 maxNotionalUsd6_,
        bool reduceOnlyRequired_,
        uint88 positionCapUsd6_
    ) internal {
        _applyShapeWithCap(shape_, maxNotionalUsd6_, reduceOnlyRequired_, positionCapUsd6_ != 0, positionCapUsd6_);
    }

    /// @dev Same as `_applyShape` but the presence of the `PerpPositionCap` substrate is explicit, so a granted cap of
    ///      zero can be told apart from an absent cap.
    function _applyShapeWithCap(
        uint8 shape_,
        uint88 maxNotionalUsd6_,
        bool reduceOnlyRequired_,
        bool hasCap_,
        uint88 positionCapUsd6_
    ) internal {
        bool hasCap = hasCap_;
        uint32 asset = _tradeAsset(shape_);
        MarketGrant[] memory grants = new MarketGrant[](shape_ == 1 ? 2 : 1);
        grants[0] = MarketGrant(asset, maxNotionalUsd6_, reduceOnlyRequired_, hasCap, positionCapUsd6_);
        uint240 bitmap = 0;
        if (shape_ == 1) {
            grants[0] = MarketGrant(NATIVE_0, maxNotionalUsd6_, reduceOnlyRequired_, hasCap, positionCapUsd6_);
            grants[1] = MarketGrant(NATIVE_1, maxNotionalUsd6_, reduceOnlyRequired_, hasCap, positionCapUsd6_);
        } else if (shape_ == 2) {
            bitmap = XYZ_PARA_DEX_BITMAP; // xyz and para enabled; only xyz is granted
        } else if (shape_ == 3) {
            bitmap = XYZ_PARA_DEX_BITMAP;
        }
        _grant(grants, bitmap, new bytes32[](0));
    }

    function _applyShape(uint8 shape_) internal {
        _applyShape(shape_, BIG_CAP, false, 0);
    }

    /// @dev Standard order: buy 1.0 at $100, GTC, cloid 1.
    function _standardOrder(uint32 asset_) internal {
        _order(asset_, true, 100e8, _unit(asset_) * _lot(asset_), false, TIF_GTC, 1);
    }

    function _oneUnitSz(uint32 asset_) internal pure returns (uint64) {
        return _unit(asset_) * _lot(asset_);
    }

    /// @dev Expects `err_` and checks that the rejected order left no CoreWriter action behind.
    function _assertRejected(
        bytes memory err_,
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal {
        uint256 callsBefore = _coreWriterCallCount();
        vm.expectRevert(err_);
        _order(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_);
        assertEq(_coreWriterCallCount(), callsBefore, "a rejected order sent no CoreWriter action");
    }

    /// @dev Sends an order that must be admitted and checks exactly one new action was sent.
    function _assertAdmitted(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal {
        _nextCoreBlock();
        uint256 callsBefore = _coreWriterCallCount();
        _order(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_);
        assertEq(_coreWriterCallCount(), callsBefore + 1, "an admitted order sent one CoreWriter action");
    }

    // ---------------------------------------------------------------------
    // 1. Transfer lock from the fuse (bare mode: no pre-hook on execute, so the revert is the fuse's)
    // ---------------------------------------------------------------------

    function testParity01TransferLockBlocksOrder() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _setPendingTransferRecord();
            _assertRejected(
                abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            vm.store(address(vault), PENDING_SLOT, bytes32(0));
            assertFalse(_isPending(), "record removed");
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 2. Inactive Core account
    // ---------------------------------------------------------------------

    function testParity02AccountNotActivated() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            core.setCoreUserExists(address(vault), false);
            _assertRejected(
                abi.encodeWithSelector(e.accountNotActivated),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            core.setCoreUserExists(address(vault), true);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 3. Market not granted
    // ---------------------------------------------------------------------

    function testParity03MarketNotGranted() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            _applyShape(s);
            uint32 ungranted = s < 2 ? uint32(5) : (s == 2 ? XYZ_SOXL_ASSET : uint32(PARA_TOTAL2_ASSET + 1));
            _assertRejected(
                abi.encodeWithSelector(e.marketNotGranted, ungranted),
                ungranted,
                true,
                100e8,
                100_000,
                false,
                TIF_GTC,
                1
            );
        }
    }

    // ---------------------------------------------------------------------
    // 4. Unsupported dex and invalid asset family
    // ---------------------------------------------------------------------

    function testParity04aUnsupportedDexTwo() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        uint32 dexTwoAsset = 120000; // dex 2 is not in the supported mask
        MarketGrant[] memory grants = new MarketGrant[](1);
        grants[0] = _plainGrant(dexTwoAsset, BIG_CAP);
        _grant(grants, 0, new bytes32[](0));
        _assertRejected(
            abi.encodeWithSelector(e.unsupportedPerpDex, uint32(2)),
            dexTwoAsset,
            true,
            100e8,
            100_000,
            false,
            TIF_GTC,
            1
        );
    }

    function testParity04bUnsupportedDexOneOnChain998() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        MarketGrant[] memory grants = new MarketGrant[](1);
        grants[0] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        _grant(grants, 0, new bytes32[](0));
        vm.chainId(998);
        _assertRejected(
            abi.encodeWithSelector(e.unsupportedPerpDex, XYZ_DEX),
            XYZ_NVDA_ASSET,
            true,
            100e8,
            100_000,
            false,
            TIF_GTC,
            1
        );
    }

    function testParity04cInvalidPerpAssetFamily() public {
        uint32[2] memory invalidAssets = [uint32(100_000), uint32(100_000_000)];
        for (uint256 i; i < invalidAssets.length; ++i) {
            MarketGrant[] memory grants = new MarketGrant[](1);
            grants[0] = _plainGrant(invalidAssets[i], BIG_CAP);
            _grant(grants, 0, new bytes32[](0));
            _assertRejected(
                abi.encodeWithSelector(HyperCoreAssetIdLib.HyperCoreInvalidPerpAsset.selector, invalidAssets[i]),
                invalidAssets[i],
                true,
                100e8,
                100_000,
                false,
                TIF_GTC,
                1
            );
        }
    }

    // ---------------------------------------------------------------------
    // 5. Dex not enabled
    // ---------------------------------------------------------------------

    function testParity05DexNotEnabled() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();

        MarketGrant[] memory xyz = new MarketGrant[](1);
        xyz[0] = _plainGrant(XYZ_NVDA_ASSET, BIG_CAP);
        _grant(xyz, 0, new bytes32[](0));
        _assertRejected(
            abi.encodeWithSelector(e.perpDexNotConfigured, XYZ_DEX),
            XYZ_NVDA_ASSET,
            true,
            100e8,
            100_000,
            false,
            TIF_GTC,
            1
        );

        MarketGrant[] memory para = new MarketGrant[](1);
        para[0] = _plainGrant(PARA_TOTAL2_ASSET, BIG_CAP);
        _grant(para, XYZ_DEX_BITMAP, new bytes32[](0)); // only xyz enabled
        _assertRejected(
            abi.encodeWithSelector(e.perpDexNotConfigured, PARA_DEX),
            PARA_TOTAL2_ASSET,
            true,
            100e8,
            100_000,
            false,
            TIF_GTC,
            1
        );

        // Native dex 0 is implicitly enabled with an empty bitmap.
        _applyShape(0);
        _assertAdmitted(NATIVE_0, true, 100e8, 1_000, false, TIF_GTC, 1);
    }

    // ---------------------------------------------------------------------
    // 6. tif
    // ---------------------------------------------------------------------

    function testParity06Tif() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            uint64 sz = _oneUnitSz(a);
            _assertRejected(abi.encodeWithSelector(e.invalidTif, uint8(0)), a, true, 100e8, sz, false, 0, 1);
            _assertRejected(abi.encodeWithSelector(e.invalidTif, uint8(4)), a, true, 100e8, sz, false, 4, 1);
            _assertAdmitted(a, true, 100e8, sz, false, HyperCoreLib.TIF_ALO, 1);
            _assertAdmitted(a, true, 100e8, sz, false, HyperCoreLib.TIF_GTC, 2);
            _assertAdmitted(a, true, 100e8, sz, false, HyperCoreLib.TIF_IOC, 3);
        }
    }

    // ---------------------------------------------------------------------
    // 7. cloid
    // ---------------------------------------------------------------------

    function testParity07CloidRequired() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _assertRejected(abi.encodeWithSelector(e.cloidRequired), a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 0);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, type(uint128).max);
        }
    }

    // ---------------------------------------------------------------------
    // 8. Zero size and zero price
    // ---------------------------------------------------------------------

    function testParity08ZeroSizeAndPrice() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _assertRejected(abi.encodeWithSelector(e.zeroAmount), a, true, 100e8, 0, false, TIF_GTC, 1);
            _assertRejected(abi.encodeWithSelector(e.zeroAmount), a, true, 0, _oneUnitSz(a), false, TIF_GTC, 1);
            _assertRejected(abi.encodeWithSelector(e.zeroAmount), a, false, 0, _oneUnitSz(a), false, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 9. Lot from the metadata under the read index
    // ---------------------------------------------------------------------

    function testParity09LotFromReadIndexMetadata() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            uint64 lot = _lot(a);
            _assertRejected(
                abi.encodeWithSelector(e.invalidLot, uint64(lot + 1), lot),
                a,
                true,
                100e8,
                lot + 1,
                false,
                TIF_GTC,
                1
            );
            _assertRejected(
                abi.encodeWithSelector(e.invalidLot, uint64((lot * 3) / 2), lot),
                a,
                true,
                100e8,
                uint64((lot * 3) / 2),
                false,
                TIF_GTC,
                1
            );
            _assertAdmitted(a, true, 100e8, lot * 2, false, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 10. Per-order notional limit: buy at limitPx, sell at max(limitPx, markPx), both read under the read index
    // ---------------------------------------------------------------------

    function testParity10aBuyNotionalUsesLimitPx() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint64 sz = _oneUnitSz(a);
            _applyShape(s, 1_000e6, false, 0);
            // 1.0 at $1001 = 1001e6 > cap 1000e6.
            _assertRejected(
                abi.encodeWithSelector(e.exceedsMaxNotional, uint256(1_001e6), uint88(1_000e6)),
                a,
                true,
                1_001e8,
                sz,
                false,
                TIF_GTC,
                1
            );
            // Exactly at the cap is admitted.
            _assertAdmitted(a, true, 1_000e8, sz, false, TIF_GTC, 1);
            // A buy is never priced at the (higher) mark.
            _assertAdmitted(a, true, 1e8, sz, false, TIF_GTC, 2);
        }
    }

    function testParity10bSellNotionalUsesMarkWhenAboveLimit() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint64 sz = _oneUnitSz(a);
            uint256 notional = _markUsd6(a); // sell at limit $1 is admitted at the mark
            _applyShape(s, uint88(notional - 1), false, 0);
            _assertRejected(
                abi.encodeWithSelector(e.exceedsMaxNotional, notional, uint88(notional - 1)),
                a,
                false,
                1e8,
                sz,
                false,
                HyperCoreLib.TIF_IOC,
                1
            );
            _applyShape(s, uint88(notional), false, 0);
            _assertAdmitted(a, false, 1e8, sz, false, HyperCoreLib.TIF_IOC, 1);
        }
    }

    function testParity10cSellNotionalUsesLimitWhenAboveMark() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint64 sz = _oneUnitSz(a);
            uint256 notional = _markUsd6(a) * 2; // limit = 2 x mark
            uint64 limitPx = uint64(notional * 100); // USD6 -> 1e8 price scale
            _applyShape(s, uint88(notional - 1), false, 0);
            _assertRejected(
                abi.encodeWithSelector(e.exceedsMaxNotional, notional, uint88(notional - 1)),
                a,
                false,
                limitPx,
                sz,
                false,
                HyperCoreLib.TIF_IOC,
                1
            );
            _applyShape(s, uint88(notional), false, 0);
            _assertAdmitted(a, false, limitPx, sz, false, HyperCoreLib.TIF_IOC, 1);
        }
    }

    function testParity10dReduceOnlySellIsAlsoAdmittedAtMark() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint256 notional = _markUsd6(a);
            _applyShape(s, uint88(notional - 1), false, 0);
            _assertRejected(
                abi.encodeWithSelector(e.exceedsMaxNotional, notional, uint88(notional - 1)),
                a,
                false,
                1e8,
                _oneUnitSz(a),
                true,
                HyperCoreLib.TIF_IOC,
                1
            );
        }
    }

    // ---------------------------------------------------------------------
    // 11. Zero mark on a sell
    // ---------------------------------------------------------------------

    function testParity11ZeroMarkRejectsSellButNotBuy() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint32 readIndex = _readIndex(a);
            _applyShape(s);
            uint64 markBefore = core.getMarkPx(readIndex);
            core.setMarkPx(readIndex, 0);
            _assertRejected(
                abi.encodeWithSelector(e.markPriceUnavailable, readIndex),
                a,
                false,
                100e8,
                _oneUnitSz(a),
                false,
                HyperCoreLib.TIF_IOC,
                1
            );
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
            core.setMarkPx(readIndex, markBefore);
        }
    }

    // ---------------------------------------------------------------------
    // 12. reduceOnlyRequired
    // ---------------------------------------------------------------------

    function testParity12ReduceOnlyRequired() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s, BIG_CAP, true, 0);
            _assertRejected(
                abi.encodeWithSelector(e.reduceOnlyRequired),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), true, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 13. Hook wiring gate: opening orders need the CapitalFlow wiring, reduce-only orders do not
    // ---------------------------------------------------------------------

    function testParity13HookWiringGate() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            HyperCoreTestHelper.wireFlows(address(vault), address(0));
            _assertRejected(
                abi.encodeWithSelector(
                    HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                    PlasmaVault.deposit.selector,
                    address(0)
                ),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), true, TIF_GTC, 1);
        }
    }

    // ---------------------------------------------------------------------
    // 14. Position cap
    // ---------------------------------------------------------------------

    function testParity14aGrowthAboveCapRevertsAndEqualCapPasses() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), int64(_unit(a))); // long 1.0
            // Buy 1.0 at $100: post-order position 2.0 = $200.
            _applyShape(s, BIG_CAP, false, 150e6);
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, uint256(200e6), uint256(150e6)),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            _applyShape(s, BIG_CAP, false, 200e6);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
        }
    }

    function testParity14bShortGrowthIsValuedAtMax() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), -int64(_unit(a))); // short 1.0
            // Sell 1.0 at limit $100: admission px = max($100, mark); post-order position -2.0.
            uint256 admission = _markUsd6(a) > 100e6 ? _markUsd6(a) : 100e6;
            uint256 post = admission * 2;
            _applyShape(s, BIG_CAP, false, uint88(post - 1));
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, post, post - 1),
                a,
                false,
                100e8,
                _oneUnitSz(a),
                false,
                HyperCoreLib.TIF_IOC,
                1
            );
            _applyShape(s, BIG_CAP, false, uint88(post));
            _assertAdmitted(a, false, 100e8, _oneUnitSz(a), false, HyperCoreLib.TIF_IOC, 1);
        }
    }

    function testParity14cReductionPassesEvenAboveCap() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), int64(_unit(a)) * 2); // long 2.0, far above the 1e6 cap
            _applyShape(s, BIG_CAP, false, 1e6);
            _assertAdmitted(a, false, 100e8, _oneUnitSz(a), false, HyperCoreLib.TIF_IOC, 1);
        }
    }

    function testParity14dNoCapDoesNothing() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), int64(_unit(a)) * 100); // huge position, no cap granted
            _applyShape(s, BIG_CAP, false, 0);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
        }
    }

    /// @dev The mock cannot tell `position` (0x800) from `position2` (0x813), so forced failures prove the source:
    ///      native markets read 0x800, HIP-3 markets read 0x813.
    function testParity14ePositionSourcePrecompile() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            bool isNative = _isNative(a);
            address used = isNative ? HyperCoreLib.POSITION_PRECOMPILE : HyperCoreLib.POSITION2_PRECOMPILE;
            address other = isNative ? HyperCoreLib.POSITION2_PRECOMPILE : HyperCoreLib.POSITION_PRECOMPILE;
            _applyShape(s, BIG_CAP, false, BIG_CAP);

            core.setFail(other, true);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 1);
            core.setFail(other, false);

            core.setFail(used, true);
            _assertRejected(
                abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, used),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                2
            );
            core.setFail(used, false);
        }
    }

    // ---------------------------------------------------------------------
    // 15. One order per Core L1 block
    // ---------------------------------------------------------------------

    function testParity15OneOrderPerL1Block() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _nextCoreBlock();
            uint64 block1 = core.getL1BlockNumber();
            _standardOrder(a);

            bytes memory rateLimited = abi.encodeWithSelector(
                HyperCorePendingLib.HyperCoreOrderRateLimited.selector,
                block1
            );
            _assertRejected(rateLimited, a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 2);

            // Two orders in one execute: the second one hits the gate set by the first.
            _nextCoreBlock();
            block1 = core.getL1BlockNumber();
            FuseAction[] memory actions = new FuseAction[](2);
            actions[0] = FuseAction({
                fuse: orderFuse,
                data: _orderCalldata(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 3)
            });
            actions[1] = FuseAction({
                fuse: orderFuse,
                data: _orderCalldata(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 4)
            });
            uint256 callsBefore = _coreWriterCallCount();
            vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, block1));
            vm.prank(TestAddresses.ALPHA);
            vault.execute(actions);
            assertEq(_coreWriterCallCount(), callsBefore, "the whole execute was rolled back");

            // A later block admits the next order.
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 5);
        }
    }

    // ---------------------------------------------------------------------
    // 16. Exact payload with the action asset
    // ---------------------------------------------------------------------

    function testParity16ExactPayloadWithActionAsset() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            uint64 sz = _oneUnitSz(a) * 3;
            _nextCoreBlock();
            uint256 callsBefore = _coreWriterCallCount();
            _order(a, true, 123e8, sz, false, HyperCoreLib.TIF_ALO, 77);
            assertEq(_coreWriterCallCount(), callsBefore + 1);
            assertEq(
                _lastOrderPayload(),
                _expectedOrderPayload(a, true, 123e8, sz, false, HyperCoreLib.TIF_ALO, 77),
                "buy payload carries the action asset"
            );

            _nextCoreBlock();
            _order(a, false, 456e8, sz, true, HyperCoreLib.TIF_IOC, 78);
            assertEq(
                _lastOrderPayload(),
                _expectedOrderPayload(a, false, 456e8, sz, true, HyperCoreLib.TIF_IOC, 78),
                "sell payload carries the action asset"
            );
        }
    }

    // ---------------------------------------------------------------------
    // 17. Mini-gate field set, no pending record
    // ---------------------------------------------------------------------

    function testParity17LastOrderL1BlockSetAndNoPendingRecord() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _nextCoreBlock();
            uint64 l1Block = core.getL1BlockNumber();
            _standardOrder(a);
            assertEq(_lastOrderL1Block(), l1Block, "lastOrderL1Block is the L1 block of the order");
            assertEq(_pendingUntil(), 0, "no pendingUntil");
            assertFalse(_isPending(), "an order creates no pending record");
        }
    }

    // ---------------------------------------------------------------------
    // 18. Event
    // ---------------------------------------------------------------------

    function testParity18EnterEventTopicAndData() public {
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            _nextCoreBlock();
            uint64 sz = _oneUnitSz(a);
            vm.recordLogs();
            _order(a, true, 100e8, sz, false, HyperCoreLib.TIF_GTC, 9);
            Vm.Log[] memory logs = vm.getRecordedLogs();

            uint256 matches;
            for (uint256 i; i < logs.length; ++i) {
                if (
                    logs[i].emitter == address(vault) &&
                    logs[i].topics.length > 0 &&
                    logs[i].topics[0] == _enterEventTopic()
                ) {
                    ++matches;
                    assertEq(logs[i].topics.length, 1, "no indexed parameters");
                    assertEq(
                        logs[i].data,
                        _enterEventData(orderFuse, a, true, 100e8, sz, false, HyperCoreLib.TIF_GTC, 9),
                        "event data"
                    );
                }
            }
            assertEq(matches, 1, "exactly one enter event");
        }
    }

    // ---------------------------------------------------------------------
    // 19. Position flip through the fuse (audit C-004 / C-007)
    // ---------------------------------------------------------------------

    /// @dev Long 1.0, tiny position cap. A sell of 2.0 flips to -1.0 (|size| unchanged: admitted above the cap, pins
    ///      the `<=` of the early return); a sell of 3.0 flips to -2.0 (|size| grows: valued at the sell admission price).
    function testParity19aFlipLongToShort() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), int64(_unit(a))); // long 1.0
            _applyShape(s, BIG_CAP, false, 1e6);
            uint256 admission = _markUsd6(a) > 100e6 ? _markUsd6(a) : 100e6;
            // Growing flip first: post -2.0, notional 2 * max(limit, mark).
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, admission * 2, uint256(1e6)),
                a,
                false,
                100e8,
                _oneUnitSz(a) * 3,
                true,
                HyperCoreLib.TIF_IOC,
                1
            );
            // Same size after the flip (post -1.0, postAbs == preAbs): admitted above the cap, reduce-only and plain.
            _assertAdmitted(a, false, 100e8, _oneUnitSz(a) * 2, true, HyperCoreLib.TIF_IOC, 2);
            _assertAdmitted(a, false, 100e8, _oneUnitSz(a) * 2, false, HyperCoreLib.TIF_IOC, 3);
            // Plain (not reduce-only) growing flip is rejected too.
            _nextCoreBlock();
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, admission * 2, uint256(1e6)),
                a,
                false,
                100e8,
                _oneUnitSz(a) * 3,
                false,
                HyperCoreLib.TIF_IOC,
                4
            );
        }
    }

    /// @dev Mirror of 19a: short 1.0, buy 2.0 flips to +1.0 (admitted), buy 3.0 flips to +2.0 (valued at the limit).
    function testParity19bFlipShortToLong() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _setPosition(_readIndex(a), -int64(_unit(a))); // short 1.0
            _applyShape(s, BIG_CAP, false, 1e6);
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, uint256(200e6), uint256(1e6)),
                a,
                true,
                100e8,
                _oneUnitSz(a) * 3,
                true,
                TIF_GTC,
                1
            );
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a) * 2, true, TIF_GTC, 2);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a) * 2, false, TIF_GTC, 3);
            _nextCoreBlock();
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, uint256(200e6), uint256(1e6)),
                a,
                true,
                100e8,
                _oneUnitSz(a) * 3,
                false,
                TIF_GTC,
                4
            );
        }
    }

    // ---------------------------------------------------------------------
    // 20. Ceiling division of both notional caps (audit C-005)
    // ---------------------------------------------------------------------

    /// @dev One lot (`sz == lot`) at `limitPx = 100e8 + 1` has `sz * px = lot * 1e10 + lot`, so the ceiling is
    ///      `lot + 1` USD6 and the floor is `lot`. The arithmetic is the same for every shape (a buy is priced at the
    ///      limit and the position grows from flat by exactly one lot), so all four shapes run it.
    function testParity20CeilDivisionBindsBothCaps() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            uint64 lot = _lot(a);
            uint88 floorUsd6 = uint88(lot);
            uint88 ceilUsd6 = floorUsd6 + 1;
            uint64 px = 100e8 + 1;

            // Per-order cap at the floor value rejects with the rounded-up notional.
            _applyShapeWithCap(s, floorUsd6, false, true, floorUsd6);
            _assertRejected(
                abi.encodeWithSelector(e.exceedsMaxNotional, uint256(ceilUsd6), floorUsd6),
                a,
                true,
                px,
                lot,
                false,
                TIF_GTC,
                1
            );

            // Per-order cap passes at the ceiling; the position cap at the floor value now binds.
            _applyShapeWithCap(s, ceilUsd6, false, true, floorUsd6);
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, uint256(ceilUsd6), uint256(floorUsd6)),
                a,
                true,
                px,
                lot,
                false,
                TIF_GTC,
                2
            );

            // Both at the ceiling: admitted.
            _applyShapeWithCap(s, ceilUsd6, false, true, ceilUsd6);
            _assertAdmitted(a, true, px, lot, false, TIF_GTC, 3);
        }
    }

    // ---------------------------------------------------------------------
    // 21. Explicit zero position cap (audit C-008)
    // ---------------------------------------------------------------------

    /// @dev A granted `PerpPositionCap` of zero is a cap (nothing may be opened), unlike an absent cap (14d).
    function testParity21ExplicitZeroPositionCap() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShapeWithCap(s, BIG_CAP, false, true, 0);
            _assertRejected(
                abi.encodeWithSelector(e.positionCapExceeded, a, uint256(100e6), uint256(0)),
                a,
                true,
                100e8,
                _oneUnitSz(a),
                false,
                TIF_GTC,
                1
            );
            // Control: the same order with the cap absent is admitted.
            _applyShapeWithCap(s, BIG_CAP, false, false, 0);
            _assertAdmitted(a, true, 100e8, _oneUnitSz(a), false, TIF_GTC, 2);
        }
    }

    // ---------------------------------------------------------------------
    // 22. Validation precedence: tif, then cloid, then zero amounts (audit C-013)
    // ---------------------------------------------------------------------

    function testParity22ValidationPrecedence() public {
        OrderFuseErrorSelectors memory e = _errorSelectors();
        for (uint8 s; s < SHAPE_COUNT; ++s) {
            uint32 a = _tradeAsset(s);
            _applyShape(s);
            uint64 sz = _oneUnitSz(a);
            // tif beats cloid.
            _assertRejected(abi.encodeWithSelector(e.invalidTif, uint8(0)), a, true, 100e8, sz, false, 0, 0);
            // tif beats cloid and zero amounts.
            _assertRejected(abi.encodeWithSelector(e.invalidTif, uint8(4)), a, true, 0, 0, false, 4, 0);
            // tif beats zero amounts.
            _assertRejected(abi.encodeWithSelector(e.invalidTif, uint8(0)), a, true, 100e8, 0, false, 0, 1);
            // cloid beats zero size and zero price.
            _assertRejected(abi.encodeWithSelector(e.cloidRequired), a, true, 100e8, 0, false, TIF_GTC, 0);
            _assertRejected(abi.encodeWithSelector(e.cloidRequired), a, true, 0, sz, false, TIF_GTC, 0);
            // cloid beats the lot check.
            _assertRejected(abi.encodeWithSelector(e.cloidRequired), a, true, 100e8, sz + 1, false, TIF_GTC, 0);
            // zero amounts beat the lot check.
            _assertRejected(abi.encodeWithSelector(e.zeroAmount), a, true, 0, sz + 1, false, TIF_GTC, 1);
        }
    }
}
