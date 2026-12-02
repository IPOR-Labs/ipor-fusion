// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreMultiMarketTestBase} from "./HyperCoreMultiMarketTestBase.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreCancelFuse} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {FuseAction, PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title HyperCoreMultiMarketBandAndGrantsTest
/// @notice Full mode (real CapitalFlow and PendingAction pre-hooks) with several held perp markets: the mark/oracle
///         band, the NAV jump breaker, the order gate and the pending-transfer lock cover every granted market; a
///         revoked grant, a malformed trailing grant and a 20-market gas upper bound (K7).
contract HyperCoreMultiMarketBandAndGrantsTest is HyperCoreMultiMarketTestBase {
    uint88 internal constant MAX_NOTIONAL = 1_000_000e6;
    /// @dev Limit price $100 and size 1 unit, both in the 1e8 order scale.
    uint64 internal constant PX = 100e8;
    uint64 internal constant SZ = 1e8;
    uint256 internal constant DEPOSIT = 1_000e6;
    uint256 internal constant SMALL = 1e6;
    uint64 internal constant HELD_SZI = 1_000;
    uint256 internal constant SMALL_BLOCK_GAS = 3_000_000;

    function _deployOrderFuse() internal override returns (address) {
        return address(new HyperCoreMultiMarketOrderFuse(MARKET_ID));
    }

    function _useRealHooks() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        usdc.mint(TestAddresses.USER, 10_000_000e6);
        vm.prank(TestAddresses.USER);
        usdc.approve(address(vault), type(uint256).max);

        _grantMarkets(_assets2(XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET));
        vm.prank(TestAddresses.USER);
        vault.deposit(DEPOSIT, TestAddresses.USER);
    }

    // ---------------------------------------------------------------------
    // 1. One held market outside the band
    // ---------------------------------------------------------------------

    function testOneHeldMarketOutsideBandBlocksShareFlowsButNotExecute() public {
        _holdNvdaAndPara();
        // para mark +20% over the Core oracle; xyz:NVDA stays inside the band.
        _setPrices(PARA_TOTAL2_INDEX, 120_000, PARA_MARK_RAW);
        bytes memory err = _deviation(PARA_TOTAL2_ASSET, 120_000, PARA_MARK_RAW);

        _expectShareFlowsRevert(err);

        // reduce-only order on the market that is outside the band passes
        uint256 calls = _coreWriterCallCount();
        _order(PARA_TOTAL2_ASSET, false, PX, SZ, true, HyperCoreLib.TIF_IOC, 1);
        assertEq(_coreWriterCallCount(), calls + 1, "reduce-only order on the out-of-band market sent");
        assertEq(
            _lastOrderPayload(),
            _expectedOrderPayload(PARA_TOTAL2_ASSET, false, PX, SZ, true, HyperCoreLib.TIF_IOC, 1),
            "reduce-only payload"
        );

        // an order on the other market passes (next Core block: one order per block)
        _nextCoreBlock();
        _order(XYZ_NVDA_ASSET, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 2);
        assertEq(_coreWriterCallCount(), calls + 2, "order on the in-band market sent");

        // cancels pass on both markets
        _cancelByCloid(PARA_TOTAL2_ASSET, 3);
        _cancelByCloid(XYZ_NVDA_ASSET, 4);
        assertEq(_coreWriterCallCount(), calls + 4, "both cancels sent");

        // still blocked by the band after the order gate has opened
        _nextCoreBlock();
        _expectShareFlowsRevert(err);

        // back inside the band the flows pass
        _setPrices(PARA_TOTAL2_INDEX, PARA_MARK_RAW, PARA_MARK_RAW);
        _expectShareFlowsPass();
    }

    function testBandChecksEveryHeldMarketIncludingNative() public {
        uint32[] memory assets = new uint32[](5);
        assets[0] = NATIVE_0;
        assets[1] = NATIVE_1;
        assets[2] = XYZ_NVDA_ASSET;
        assets[3] = XYZ_SOXL_ASSET;
        assets[4] = PARA_TOTAL2_ASSET;
        _grantMarkets(assets);

        for (uint256 i; i < assets.length; ++i) {
            uint32 readIndex = _readIndex(assets[i]);
            _setPosition(readIndex, int64(HELD_SZI));
        }
        _setDexEquity(XYZ_DEX, 300e6);
        _setDexEquity(PARA_DEX, 300e6);
        _refresh();
        _expectShareFlowsPass();

        for (uint256 i; i < assets.length; ++i) {
            uint32 readIndex = _readIndex(assets[i]);
            uint64 oraclePx = HyperCoreLib.oraclePx(readIndex);
            // alternate +30% and -30% so both directions are covered
            uint64 markPx = i % 2 == 0 ? (oraclePx * 130) / 100 : (oraclePx * 70) / 100;
            _setPrices(readIndex, markPx, oraclePx);

            _expectShareFlowsRevert(_deviation(assets[i], markPx, oraclePx));

            _setPrices(readIndex, oraclePx, oraclePx);
            // every other market is inside the band, so the flows pass again
            _expectShareFlowsPass();
        }
    }

    // ---------------------------------------------------------------------
    // 2. NAV jump on the aggregate across dexes
    // ---------------------------------------------------------------------

    function testNavJumpBreakerTripsOnTheAggregateAcrossDexes() public {
        _setDexEquity(XYZ_DEX, 500e6);
        _setDexEquity(PARA_DEX, 500e6);
        _refresh();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "stored value 1000");

        // +300 on xyz alone: 30% of the stored value, inside the default 50%
        uint256 snap = vm.snapshotState();
        _setDexEquity(XYZ_DEX, 800e6);
        _refresh();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_300e6, "xyz +300 passes");
        assertTrue(vm.revertToState(snap));

        // +300 on para alone passes
        snap = vm.snapshotState();
        _setDexEquity(PARA_DEX, 800e6);
        _refresh();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_300e6, "para +300 passes");
        assertTrue(vm.revertToState(snap));

        // together: 60% of the stored value
        _setDexEquity(XYZ_DEX, 800e6);
        _setDexEquity(PARA_DEX, 800e6);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreValuationLib.HyperCoreNavJumpExceeded.selector,
            uint256(1_000e18),
            uint256(1_600e18),
            uint256(5_000)
        );
        vm.expectRevert(err);
        _refresh();
        vm.expectRevert(err);
        vm.prank(TestAddresses.USER);
        vault.deposit(SMALL, TestAddresses.USER);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "stored value unchanged by the reverted refresh");
    }

    // ---------------------------------------------------------------------
    // 3. Order gate
    // ---------------------------------------------------------------------

    function testOrderOnAnyMarketBlocksShareFlowsUntilNextCoreBlock() public {
        uint32[] memory assets = new uint32[](3);
        assets[0] = NATIVE_0;
        assets[1] = XYZ_NVDA_ASSET;
        assets[2] = PARA_TOTAL2_ASSET;
        _grantMarkets(assets);

        for (uint256 i; i < assets.length; ++i) {
            uint256 snap = vm.snapshotState();
            uint64 orderBlock = core.getL1BlockNumber();

            _order(assets[i], true, PX, SZ, false, HyperCoreLib.TIF_GTC, uint128(10 + i));
            assertEq(_lastOrderL1Block(), orderBlock, "order recorded in the current Core block");

            _expectShareFlowsRevert(
                abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderInFlight.selector, orderBlock)
            );

            _nextCoreBlock();
            _expectShareFlowsPass();
            assertTrue(vm.revertToState(snap));
        }
    }

    // ---------------------------------------------------------------------
    // 4. Pending transfer lock
    // ---------------------------------------------------------------------

    function testPendingTransferBlocksOrdersAndCancelsOnAllMarkets() public {
        uint32[] memory assets = new uint32[](3);
        assets[0] = NATIVE_0;
        assets[1] = XYZ_NVDA_ASSET;
        assets[2] = PARA_TOTAL2_ASSET;
        _grantMarkets(assets);

        _setPendingTransferRecord();
        assertTrue(_isPending(), "pending record present");
        bytes memory err = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil());
        uint256 calls = _coreWriterCallCount();

        for (uint256 i; i < assets.length; ++i) {
            vm.expectRevert(err);
            _order(assets[i], true, PX, SZ, false, HyperCoreLib.TIF_IOC, uint128(20 + i));

            vm.expectRevert(err);
            _order(assets[i], false, PX, SZ, true, HyperCoreLib.TIF_IOC, uint128(30 + i));

            vm.expectRevert(err);
            _cancelByCloid(assets[i], uint128(40 + i));

            vm.expectRevert(err);
            _cancelByOid(assets[i], uint64(50 + i));
        }
        assertEq(_coreWriterCallCount(), calls, "no action reached CoreWriter while the transfer is pending");

        // once the pending window has passed the lock is released on every market
        vm.warp(_pendingUntil() + 1);
        _order(XYZ_NVDA_ASSET, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 60);
        assertEq(_coreWriterCallCount(), calls + 1, "order passes after the pending window");
    }

    // ---------------------------------------------------------------------
    // 5. Revoked grant of one of two held markets
    // ---------------------------------------------------------------------

    function testRevokedGrantOfOneOfTwoHeldMarkets() public {
        _holdNvdaAndPara();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "xyz 500 + para 500");

        // revoke para:TOTAL2, keep xyz:NVDA
        _grantMarkets(_assets1(XYZ_NVDA_ASSET));

        // para mark far outside the band: no longer checked
        _setPrices(PARA_TOTAL2_INDEX, 150_000, PARA_MARK_RAW);
        _expectShareFlowsPass();

        // the para equity is still part of the value
        _refresh();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "para equity still in NAV after the revoke");

        // order and cancel on para revert for the missing grant, nothing is sent
        uint256 calls = _coreWriterCallCount();
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreMultiMarketOrderFuse.HyperCoreMultiMarketOrderFuseMarketNotGranted.selector,
                PARA_TOTAL2_ASSET
            )
        );
        _order(PARA_TOTAL2_ASSET, false, PX, SZ, true, HyperCoreLib.TIF_IOC, 70);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreCancelFuse.HyperCoreCancelFuseMarketNotGranted.selector, PARA_TOTAL2_ASSET)
        );
        _cancelByCloid(PARA_TOTAL2_ASSET, 71);
        assertEq(_coreWriterCallCount(), calls, "nothing sent for the revoked market");

        // xyz:NVDA still trades
        _nextCoreBlock();
        _order(XYZ_NVDA_ASSET, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 72);
        _cancelByCloid(XYZ_NVDA_ASSET, 73);
        assertEq(_coreWriterCallCount(), calls + 2, "xyz:NVDA order and cancel sent");

        // and is still covered by the band
        _nextCoreBlock();
        uint64 nvdaOracle = HyperCoreLib.oraclePx(XYZ_NVDA_INDEX);
        uint64 nvdaMark = (nvdaOracle * 130) / 100;
        _setPrices(XYZ_NVDA_INDEX, nvdaMark, nvdaOracle);
        _expectShareFlowsRevert(_deviation(XYZ_NVDA_ASSET, nvdaMark, nvdaOracle));
    }

    // ---------------------------------------------------------------------
    // 6. Malformed trailing PerpMarket grant (DA-2)
    // ---------------------------------------------------------------------

    function testMalformedTrailingPerpMarketGrantFreezesShareFlowsWhileOrdersPass() public {
        _holdNvdaAndPara();

        // a PerpMarket substrate with dirty low bits, appended after the valid grants
        bytes32 malformed = bytes32(
            uint256(HyperCoreSubstrateLib.encodePerpMarket(XYZ_SOXL_ASSET, MAX_NOTIONAL, false)) | 1
        );
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = malformed;
        _grant(_grants(_assets2(XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET)), XYZ_PARA_DEX_BITMAP, extra);

        // the order fuse reads substrates only up to the first match, so orders and cancels still pass
        uint256 calls = _coreWriterCallCount();
        _order(XYZ_NVDA_ASSET, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 80);
        _cancelByCloid(PARA_TOTAL2_ASSET, 81);
        assertEq(_coreWriterCallCount(), calls + 2, "order and cancel pass with the malformed grant present");

        // the next Core block opens the order gate; the band then decodes the malformed substrate
        _nextCoreBlock();
        bytes memory err = abi.encodeWithSelector(HyperCoreSubstrateLib.HyperCoreInvalidSubstrate.selector, malformed);
        vm.expectRevert(err);
        vm.prank(TestAddresses.USER);
        vault.deposit(SMALL, TestAddresses.USER);
        vm.expectRevert(err);
        vm.prank(TestAddresses.USER);
        vault.redeem(SMALL, TestAddresses.USER, TestAddresses.USER);
        _expectShareFlowsRevert(err);

        // a valid grant list restores the flows
        _grantMarkets(_assets2(XYZ_NVDA_ASSET, PARA_TOTAL2_ASSET));
        _expectShareFlowsPass();
    }

    // ---------------------------------------------------------------------
    // 7. Gas upper bound with 20 held markets (DA-9)
    // ---------------------------------------------------------------------

    /// @dev Upper bound on cold EVM state with mocked precompiles (their cost differs from mainnet); the mainnet cost
    ///      comes from the live test receipt. Not a pinned constant: share-priced flows and an `execute` with an order
    ///      stay inside the 3,000,000 gas HyperEVM small block with 20 PerpMarket grants, 20 PerpPositionCap grants
    ///      and 20 positions. Before each measured call every account the call touches is cooled (`vm.cool`), so the
    ///      vault, substrate storage, fuses, oracle and the etched precompile and CoreWriter mocks are priced cold.
    ///      Markets: native 0..9 (2..9 registered here), xyz 10002, 10107 (fixtures), 10003, 10004, 10005 (registered
    ///      here) and para 80000 (fixture), 80001..80004 (registered here).
    function testShareFlowAndOrderGasWithTwentyHeldMarketsStayBelowSmallBlock() public {
        uint32[] memory assets = _twentyMarkets();
        MarketGrant[] memory grants = new MarketGrant[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            grants[i] = MarketGrant({
                asset: assets[i],
                maxNotionalUsd6: MAX_NOTIONAL,
                reduceOnlyRequired: false,
                hasPositionCap: true,
                positionCapUsd6: MAX_NOTIONAL
            });
            _setPosition(_readIndex(assets[i]), int64(HELD_SZI));
        }
        _grant(grants, XYZ_PARA_DEX_BITMAP, new bytes32[](0));
        _setDexEquity(XYZ_DEX, 300e6);
        _setDexEquity(PARA_DEX, 300e6);
        _refresh();

        _coolAccountsTouchedBy(TestAddresses.USER, abi.encodeCall(PlasmaVault.deposit, (SMALL, TestAddresses.USER)));
        uint256 gasBefore = gasleft();
        vm.prank(TestAddresses.USER);
        vault.deposit(SMALL, TestAddresses.USER);
        uint256 depositGas = gasBefore - gasleft();

        _coolAccountsTouchedBy(
            TestAddresses.USER,
            abi.encodeCall(PlasmaVault.redeem, (SMALL, TestAddresses.USER, TestAddresses.USER))
        );
        gasBefore = gasleft();
        vm.prank(TestAddresses.USER);
        vault.redeem(SMALL, TestAddresses.USER, TestAddresses.USER);
        uint256 redeemGas = gasBefore - gasleft();

        // the last grant is the worst case for the substrate scans
        uint32 lastAsset = assets[assets.length - 1];
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: orderFuse,
            data: _orderCalldata(lastAsset, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 90)
        });
        _coolAccountsTouchedBy(TestAddresses.ALPHA, abi.encodeCall(PlasmaVault.execute, (actions)));
        uint256 calls = _coreWriterCallCount();
        gasBefore = gasleft();
        _order(lastAsset, true, PX, SZ, false, HyperCoreLib.TIF_IOC, 90);
        uint256 orderGas = gasBefore - gasleft();
        assertEq(_coreWriterCallCount(), calls + 1, "the order was sent");

        emit log_named_uint("deposit gas, 20 held markets", depositGas);
        emit log_named_uint("redeem gas, 20 held markets", redeemGas);
        emit log_named_uint("execute order gas, 20 held markets", orderGas);

        assertLt(depositGas, SMALL_BLOCK_GAS, "deposit below the small block");
        assertLt(redeemGas, SMALL_BLOCK_GAS, "redeem below the small block");
        assertLt(orderGas, SMALL_BLOCK_GAS, "execute with an order below the small block");
    }

    // ---------------------------------------------------------------------
    // Local helpers
    // ---------------------------------------------------------------------

    /// @dev Records the accounts touched by `data` sent to the vault from `caller_` in a snapshot, reverts the snapshot
    ///      and cools those accounts (and the vault, its access manager and the fuses), so the measured call that
    ///      follows is the first to touch them in this transaction. Follows
    ///      `VaultRemovalSweepPlasmaVaultMaxViewsTest._coolTouchedAccounts`.
    function _coolAccountsTouchedBy(address caller_, bytes memory data_) internal {
        uint256 snapshot = vm.snapshotState();
        vm.startStateDiffRecording();
        vm.prank(caller_);
        (bool ok, ) = address(vault).call(data_);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        vm.revertToState(snapshot);
        assertTrue(ok, "the recorded call succeeds");
        for (uint256 i; i < accesses.length; ++i) {
            address account = accesses[i].account;
            if (account != address(this) && account != address(vm)) {
                vm.cool(account);
            }
        }
        vm.cool(address(vault));
        vm.cool(address(accessManager));
        vm.cool(orderFuse);
        vm.cool(address(balanceFuse));
        vm.cool(address(oracle));
        vm.cool(address(core));
        vm.cool(address(coreWriter));
    }

    function _twentyMarkets() internal returns (uint32[] memory assets) {
        assets = new uint32[](20);
        uint256 n;
        for (uint32 i; i < 10; ++i) {
            if (i >= 2) {
                _registerMarket(i, string.concat("N", vm.toString(uint256(i))), 4, 25, false);
                _setPrices(i, 20_000, 20_000);
            }
            assets[n++] = i;
        }
        uint32[10] memory hip3Indexes = [
            XYZ_NVDA_INDEX,
            XYZ_SOXL_INDEX,
            10003,
            10004,
            10005,
            PARA_TOTAL2_INDEX,
            80001,
            80002,
            80003,
            80004
        ];
        for (uint256 i; i < hip3Indexes.length; ++i) {
            assets[n++] = 100_000 + hip3Indexes[i];
            // the fixtures already register 10002, 10107 and 80000
            if (
                hip3Indexes[i] != XYZ_NVDA_INDEX &&
                hip3Indexes[i] != XYZ_SOXL_INDEX &&
                hip3Indexes[i] != PARA_TOTAL2_INDEX
            ) {
                _registerMarket(hip3Indexes[i], string.concat("S", vm.toString(uint256(hip3Indexes[i]))), 4, 25, false);
                _setPrices(hip3Indexes[i], 20_000, 20_000);
            }
        }
    }

    function _readIndex(uint32 asset_) internal pure returns (uint32) {
        return asset_ < 10_000 ? asset_ : asset_ - 100_000;
    }

    function _assets1(uint32 a_) internal pure returns (uint32[] memory assets) {
        assets = new uint32[](1);
        assets[0] = a_;
    }

    function _assets2(uint32 a_, uint32 b_) internal pure returns (uint32[] memory assets) {
        assets = new uint32[](2);
        assets[0] = a_;
        assets[1] = b_;
    }

    function _grants(uint32[] memory assets_) internal pure returns (MarketGrant[] memory grants) {
        grants = new MarketGrant[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            grants[i] = _plainGrant(assets_[i], MAX_NOTIONAL);
        }
    }

    function _grantMarkets(uint32[] memory assets_) internal {
        _grant(_grants(assets_), XYZ_PARA_DEX_BITMAP, new bytes32[](0));
    }

    /// @dev Positions on xyz:NVDA and para:TOTAL2 with 500 USDC of equity on each dex, booked into the market value.
    function _holdNvdaAndPara() internal {
        _setPosition(XYZ_NVDA_INDEX, int64(HELD_SZI));
        _setPosition(PARA_TOTAL2_INDEX, int64(HELD_SZI));
        _setDexEquity(XYZ_DEX, 500e6);
        _setDexEquity(PARA_DEX, 500e6);
        _refresh();
    }

    function _deviation(uint32 asset_, uint64 mark_, uint64 oracle_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(HyperCoreValuationLib.HyperCoreMarkOracleDeviation.selector, asset_, mark_, oracle_);
    }

    /// @dev deposit, mint, withdraw and redeem each revert with exactly `err_`.
    function _expectShareFlowsRevert(bytes memory err_) internal {
        address user = TestAddresses.USER;
        vm.expectRevert(err_);
        vm.prank(user);
        vault.deposit(SMALL, user);
        vm.expectRevert(err_);
        vm.prank(user);
        vault.mint(SMALL, user);
        vm.expectRevert(err_);
        vm.prank(user);
        vault.withdraw(SMALL, user, user);
        vm.expectRevert(err_);
        vm.prank(user);
        vault.redeem(SMALL, user, user);
    }

    function _expectShareFlowsPass() internal {
        address user = TestAddresses.USER;
        vm.prank(user);
        assertGt(vault.deposit(SMALL, user), 0, "deposit passes");
        vm.prank(user);
        assertGt(vault.mint(SMALL, user), 0, "mint passes");
        vm.prank(user);
        assertGt(vault.withdraw(SMALL, user, user), 0, "withdraw passes");
        vm.prank(user);
        assertGt(vault.redeem(SMALL, user, user), 0, "redeem passes");
    }
}
