// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";

import {HyperCoreDepositFuse} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {HyperCoreSendFuse} from "../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {HyperCoreMarginFuse} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreCancelFuse,
    HyperCoreCancelFuseCancelByCloidData,
    HyperCoreCancelFuseCancelByOidData
} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";
import {HyperCorePendingActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingActionPreHook.sol";
import {HyperCoreCapitalFlowPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowPreHook.sol";

import {HyperCoreTestHelper, HyperCoreMockUsdc} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {MockCoreDepositWallet} from "./mocks/MockCoreDepositWallet.sol";
import {HyperCoreHip3RawFixtures} from "./fixtures/HyperCoreHip3RawFixtures.sol";

import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @dev Fixed $1 (8-decimal) price for every asset; USDC is the only priced asset in these suites.
///      Local copy so the shared base does not depend on another test file.
contract HyperCoreMultiMarketOracle is IPriceOracleMiddleware {
    function getAssetPrice(address) external pure returns (uint256 assetPrice, uint256 decimals) {
        return (1e8, 8);
    }

    function getAssetsPrices(
        address[] calldata assets_
    ) external pure returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        assetPrices = new uint256[](assets_.length);
        decimalsList = new uint256[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            assetPrices[i] = 1e8;
            decimalsList[i] = 8;
        }
    }

    function getSourceOfAssetPrice(address) external pure returns (address) {
        return address(0);
    }

    function setAssetsPricesSources(address[] calldata, address[] calldata) external {}

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY() external pure returns (address) {
        return address(0x0000000000000000000000000000000000000348);
    }

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY_DECIMALS() external pure returns (uint256) {
        return 18;
    }
}

/// @title HyperCoreMultiMarketTestBase
/// @notice Shared environment for HyperCore order-fuse suites: chain id 999, the HyperCore mocks, a real PlasmaVault
///         with the deposit, send, margin, cancel and balance fuses, and an order fuse supplied by the concrete suite.
/// @dev The base imports neither order fuse. The order fuse is deployed through `_deployOrderFuse()` and orders are
///      encoded with the signature `enter((uint32,bool,uint64,uint64,bool,uint8,uint128))`. The test plays HyperCore:
///      after each action it sets the mock state the way Core would and refreshes the market.
abstract contract HyperCoreMultiMarketTestBase is Test {
    uint256 internal constant MARKET_ID = IporFusionMarkets.HYPERCORE;
    bytes32 internal constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;
    string internal constant ORDER_ENTER_SIGNATURE = "enter((uint32,bool,uint64,uint64,bool,uint8,uint128))";

    // Native markets (read index == action asset).
    uint32 internal constant NATIVE_0 = 0; // mock default BTC: szDecimals 5, lot 1_000
    uint32 internal constant NATIVE_1 = 1; // registered here: szDecimals 4, lot 10_000
    // HIP-3 markets: action asset = 100_000 + read index.
    uint32 internal constant XYZ_NVDA_ASSET = 110002;
    uint32 internal constant XYZ_NVDA_INDEX = 10002;
    uint32 internal constant XYZ_SOXL_ASSET = 110107;
    uint32 internal constant XYZ_SOXL_INDEX = 10107;
    uint32 internal constant PARA_TOTAL2_ASSET = 180000;
    uint32 internal constant PARA_TOTAL2_INDEX = 80000;
    uint32 internal constant XYZ_DEX = 1;
    uint32 internal constant PARA_DEX = 8;
    /// @dev Bits 1 and 8 set: the xyz and para dexes.
    uint240 internal constant XYZ_PARA_DEX_BITMAP = 258;
    uint240 internal constant XYZ_DEX_BITMAP = 2;

    /// @dev Mock mark prices in the raw HyperCore scale `price * 10^(6 - szDecimals)`.
    uint64 internal constant NATIVE_0_MARK_RAW = 400; // $40 at szDecimals 5
    uint64 internal constant NATIVE_1_MARK_RAW = 20_000; // $200 at szDecimals 4
    uint64 internal constant PARA_MARK_RAW = 100_000; // $100 at szDecimals 3

    /// @dev One grant of a perp market, with the optional aggregate position cap.
    struct MarketGrant {
        uint32 asset;
        uint88 maxNotionalUsd6;
        bool reduceOnlyRequired;
        bool hasPositionCap;
        uint88 positionCapUsd6;
    }

    HyperCoreMockState internal core;
    MockCoreWriter internal coreWriter;
    PlasmaVault internal vault;
    HyperCoreMockUsdc internal usdc;
    IporFusionAccessManager internal accessManager;
    HyperCoreMultiMarketOracle internal oracle;
    MockCoreDepositWallet internal depositWallet;
    address internal usdcSystemAddress;

    HyperCoreDepositFuse internal depositFuse;
    HyperCoreSendFuse internal sendFuse;
    HyperCoreMarginFuse internal marginFuse;
    HyperCoreCancelFuse internal cancelFuse;
    HyperCoreBalanceFuse internal balanceFuse;
    address internal orderFuse;

    /// @notice Deploys the order fuse under test for `MARKET_ID`.
    function _deployOrderFuse() internal virtual returns (address);

    /// @notice false = bare mode (marker-only hook, no hook on `execute`): a transfer-lock revert comes from the fuse.
    ///         true = full mode (CapitalFlow and PendingAction pre-hooks wired like production).
    function _useRealHooks() internal view virtual returns (bool) {
        return false;
    }

    function setUp() public virtual {
        vm.chainId(999);
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(100);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager, usdc, ) = HyperCoreTestHelper.deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();

        oracle = new HyperCoreMultiMarketOracle();
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(oracle));

        depositFuse = new HyperCoreDepositFuse(MARKET_ID);
        sendFuse = new HyperCoreSendFuse(MARKET_ID);
        marginFuse = new HyperCoreMarginFuse(MARKET_ID);
        cancelFuse = new HyperCoreCancelFuse(MARKET_ID);
        balanceFuse = new HyperCoreBalanceFuse(MARKET_ID);
        orderFuse = _deployOrderFuse();

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory fuses = new address[](5);
        fuses[0] = address(depositFuse);
        fuses[1] = address(sendFuse);
        fuses[2] = address(marginFuse);
        fuses[3] = orderFuse;
        fuses[4] = address(cancelFuse);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, address(balanceFuse));
        vm.stopPrank();

        usdcSystemAddress = HyperCoreLib.systemAddress(HyperCoreLib.USDC_TOKEN);
        depositWallet = new MockCoreDepositWallet(address(usdc));
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(depositWallet),
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );

        if (_useRealHooks()) {
            _installRealHooks();
        }

        _registerMarket(NATIVE_1, "ETH", 4, 25, false);
        _setPrices(NATIVE_0, NATIVE_0_MARK_RAW, NATIVE_0_MARK_RAW);
        _setPrices(NATIVE_1, NATIVE_1_MARK_RAW, NATIVE_1_MARK_RAW);
        _registerFixtureMarkets();

        core.setCoreUserExists(address(vault), true);
    }

    // ---------------------------------------------------------------------
    // Grants
    // ---------------------------------------------------------------------

    /// @notice Replaces the whole substrate list of the market: SpotToken(0), SendCap, two Destinations, one
    ///         PerpMarket (and PerpPositionCap when set) per grant, `PerpDexIds`, `SpotSendBridgeEnabled`, the NAV
    ///         jump floor, and finally `extra_` (so a malformed substrate can be appended).
    function _grant(MarketGrant[] memory grants_, uint240 dexBitmap_, bytes32[] memory extra_) internal {
        uint256 capCount;
        for (uint256 i; i < grants_.length; ++i) {
            if (grants_[i].hasPositionCap) ++capCount;
        }
        bytes32[] memory subs = new bytes32[](6 + grants_.length + capCount + extra_.length);
        uint256 n;
        subs[n++] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, address(usdc));
        subs[n++] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, type(uint128).max);
        subs[n++] = HyperCoreSubstrateLib.encodeDestination(usdcSystemAddress);
        subs[n++] = HyperCoreSubstrateLib.encodeDestination(address(vault));
        for (uint256 i; i < grants_.length; ++i) {
            subs[n++] = HyperCoreSubstrateLib.encodePerpMarket(
                grants_[i].asset,
                grants_[i].maxNotionalUsd6,
                grants_[i].reduceOnlyRequired
            );
            if (grants_[i].hasPositionCap) {
                subs[n++] = HyperCoreSubstrateLib.encodePerpPositionCap(grants_[i].asset, grants_[i].positionCapUsd6);
            }
        }
        subs[n++] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.PerpDexIds, dexBitmap_);
        subs[n++] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.SpotSendBridgeEnabled, 1);
        for (uint256 i; i < extra_.length; ++i) {
            subs[n++] = extra_[i];
        }
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault, MARKET_ID, NavJumpFloorFixture.withFloor(subs));
    }

    /// @dev Convenience: a single plain grant (no position cap, not reduce-only).
    function _plainGrant(uint32 asset_, uint88 maxNotionalUsd6_) internal pure returns (MarketGrant memory) {
        return
            MarketGrant({
                asset: asset_,
                maxNotionalUsd6: maxNotionalUsd6_,
                reduceOnlyRequired: false,
                hasPositionCap: false,
                positionCapUsd6: 0
            });
    }

    // ---------------------------------------------------------------------
    // Orders and cancels (ALPHA through vault.execute)
    // ---------------------------------------------------------------------

    function _order(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal {
        _orderVia(orderFuse, asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_);
    }

    function _orderVia(
        address fuse_,
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: fuse_,
            data: _orderCalldata(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_)
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    function _orderCalldata(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal pure returns (bytes memory) {
        return
            abi.encodeWithSignature(
                ORDER_ENTER_SIGNATURE,
                OrderData({
                    asset: asset_,
                    isBuy: isBuy_,
                    limitPx: limitPx_,
                    sz: sz_,
                    reduceOnly: reduceOnly_,
                    tif: tif_,
                    cloid: cloid_
                })
            );
    }

    /// @dev Layout-identical to the order fuses' enter structs; lets the base encode without importing them.
    struct OrderData {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint8 tif;
        uint128 cloid;
    }

    function _cancelByCloid(uint32 asset_, uint128 cloid_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(cancelFuse),
            data: abi.encodeCall(
                HyperCoreCancelFuse.enterCancelByCloid,
                (HyperCoreCancelFuseCancelByCloidData({asset: asset_, cloid: cloid_}))
            )
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    function _cancelByOid(uint32 asset_, uint64 oid_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(cancelFuse),
            data: abi.encodeCall(
                HyperCoreCancelFuse.enterCancelByOid,
                (HyperCoreCancelFuseCancelByOidData({asset: asset_, oid: oid_}))
            )
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    // ---------------------------------------------------------------------
    // Core clock and market refresh
    // ---------------------------------------------------------------------

    function _nextCoreBlock() internal {
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
    }

    function _marketArray() internal pure returns (uint256[] memory markets) {
        markets = new uint256[](1);
        markets[0] = MARKET_ID;
    }

    function _refresh() internal {
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(_marketArray());
    }

    function _settleAndRefresh() internal {
        vm.warp(block.timestamp + 61);
        _nextCoreBlock();
        _refresh();
    }

    // ---------------------------------------------------------------------
    // Core state
    // ---------------------------------------------------------------------

    function _setDexEquity(uint32 dex_, int64 equityUsd6_) internal {
        core.setAccountMarginSummary(
            dex_,
            address(vault),
            HyperCoreMockState.AccountMarginSummary({
                accountValue: equityUsd6_,
                marginUsed: 0,
                ntlPos: 0,
                rawUsd: equityUsd6_
            })
        );
    }

    function _setSpotUsdc(uint64 totalWei_) internal {
        core.setSpotBalance(
            address(vault),
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: totalWei_, hold: 0, entryNtl: 0})
        );
    }

    /// @dev `szi_` is in units of 10^-szDecimals of the market; `readIndex_` is the read index, not the action asset.
    function _setPosition(uint32 readIndex_, int64 szi_) internal {
        core.setPosition(
            address(vault),
            readIndex_,
            HyperCoreMockState.Position({szi: szi_, entryNtl: 0, isolatedRawUsd: 0, leverage: 1, isIsolated: false})
        );
    }

    function _setPrices(uint32 readIndex_, uint64 markRaw_, uint64 oracleRaw_) internal {
        core.setMarkPx(readIndex_, markRaw_);
        core.setOraclePx(readIndex_, oracleRaw_);
    }

    function _registerMarket(
        uint32 readIndex_,
        string memory coin_,
        uint8 szDecimals_,
        uint8 maxLeverage_,
        bool onlyIsolated_
    ) internal {
        core.setPerpAssetInfo(
            readIndex_,
            HyperCoreMockState.PerpAssetInfo({
                coin: coin_,
                marginTableId: 0,
                szDecimals: szDecimals_,
                maxLeverage: maxLeverage_,
                onlyIsolated: onlyIsolated_
            })
        );
    }

    /// @dev Registers xyz:NVDA (10002), xyz:SOXL (10107) and para:TOTAL2 (80000) with the mainnet metadata of
    ///      `HyperCoreHip3RawFixtures`; para has no recorded mark, so it gets `PARA_MARK_RAW`.
    function _registerFixtureMarkets() internal {
        _registerFromFixture(XYZ_NVDA_INDEX, HyperCoreHip3RawFixtures.perpAssetInfoXyzNvda());
        _setPrices(XYZ_NVDA_INDEX, HyperCoreHip3RawFixtures.nvdaMarkPx(), HyperCoreHip3RawFixtures.nvdaOraclePx());
        _registerFromFixture(XYZ_SOXL_INDEX, HyperCoreHip3RawFixtures.perpAssetInfoXyzSoxl());
        _setPrices(XYZ_SOXL_INDEX, HyperCoreHip3RawFixtures.soxlMarkPx(), HyperCoreHip3RawFixtures.soxlOraclePx());
        _registerFromFixture(PARA_TOTAL2_INDEX, HyperCoreHip3RawFixtures.perpAssetInfoParaTotal2());
        _setPrices(PARA_TOTAL2_INDEX, PARA_MARK_RAW, PARA_MARK_RAW);
    }

    function _registerFromFixture(uint32 readIndex_, bytes memory raw_) private {
        HyperCoreLib.PerpAssetInfo memory info = abi.decode(raw_, (HyperCoreLib.PerpAssetInfo));
        _registerMarket(readIndex_, info.coin, info.szDecimals, info.maxLeverage, info.onlyIsolated);
    }

    /// @dev Writes a time-settled Transfer record straight into the vault's pending slot, as an earlier transfer would
    ///      have left it: `pendingUntil` in the future, `actionClass` = Transfer, no effect. Same record as
    ///      `HyperCoreHip3PendingStateSetter` in `HyperCoreHip3ValuationTest.t.sol`, but written with `vm.store`
    ///      because the vault here is a real PlasmaVault.
    function _setPendingTransferRecord() internal {
        uint256 slot0 = uint256(uint64(block.timestamp + 100)) | (uint256(1) << 192);
        vm.store(address(vault), PENDING_SLOT, bytes32(slot0));
    }

    // ---------------------------------------------------------------------
    // Reads
    // ---------------------------------------------------------------------

    function _lastOrderPayload() internal view returns (bytes memory) {
        return coreWriter.lastAction();
    }

    function _coreWriterCallCount() internal view returns (uint256) {
        return coreWriter.callCount();
    }

    /// @dev True when a pending record (pendingUntil or action class) is present.
    function _isPending() internal view returns (bool) {
        uint256 slot0 = uint256(vm.load(address(vault), PENDING_SLOT));
        return uint64(slot0) != 0 || uint8(slot0 >> 192) != 0;
    }

    /// @dev The persistent order mini-gate field (slot 9 of the pending struct).
    function _lastOrderL1Block() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 9))));
    }

    function _pendingUntil() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(vault), PENDING_SLOT)));
    }

    function _expectedOrderPayload(
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint8 tif_,
        uint128 cloid_
    ) internal pure returns (bytes memory) {
        return
            abi.encodePacked(
                bytes1(uint8(1)),
                bytes3(HyperCoreLib.ACTION_LIMIT_ORDER),
                abi.encode(asset_, isBuy_, limitPx_, sz_, reduceOnly_, tif_, cloid_)
            );
    }

    // ---------------------------------------------------------------------
    // Hooks
    // ---------------------------------------------------------------------

    /// @dev Full mode wiring, as in `HyperCoreHip3FlowTest.t.sol`: PendingAction on `execute` and
    ///      `updateMarketsBalances`, CapitalFlow on the six share-priced selectors.
    function _installRealHooks() internal {
        address pendingHook = address(new HyperCorePendingActionPreHook());
        address capitalFlowHook = address(new HyperCoreCapitalFlowPreHook());

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        selectors[2] = PlasmaVault.deposit.selector;
        selectors[3] = PlasmaVault.depositWithPermit.selector;
        selectors[4] = PlasmaVault.mint.selector;
        selectors[5] = PlasmaVault.withdraw.selector;
        selectors[6] = PlasmaVault.redeem.selector;
        selectors[7] = PlasmaVault.redeemFromRequest.selector;

        address[] memory implementations = new address[](8);
        implementations[0] = pendingHook;
        implementations[1] = pendingHook;
        for (uint256 i = 2; i < 8; ++i) {
            implementations[i] = capitalFlowHook;
        }

        bytes32[][] memory substrates = new bytes32[][](8);
        for (uint256 i; i < 8; ++i) {
            substrates[i] = new bytes32[](0);
        }

        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPreHookImplementations(selectors, implementations, substrates);
    }
}
