// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceOracleMiddleware} from "../../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {IporFusionMarkets} from "../../../../contracts/libraries/IporFusionMarkets.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSupportedDexLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSupportedDexLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {ICoreDepositWallet} from "../../../../contracts/fuses/hypercore/ICoreDepositWallet.sol";

import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "../mocks/MockCoreWriter.sol";
import {HyperCoreHip3RawFixtures} from "../fixtures/HyperCoreHip3RawFixtures.sol";
import {NavJumpFloorFixture} from "../HyperCoreNavJumpFloorFixture.sol";

import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../../test_helpers/TestAddresses.sol";

/// @dev Fixed $1 (8-decimal) price for every asset; native USDC is the only priced asset in this suite.
contract HyperCoreMultiMarketForkOracle is IPriceOracleMiddleware {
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

/// @dev Minimal view of the deployed HyperCore fuses (all of them expose the same two getters).
interface IDeployedHyperCoreFuse {
    // solhint-disable-next-line func-name-mixedcase
    function MARKET_ID() external view returns (uint256);

    // solhint-disable-next-line func-name-mixedcase
    function VERSION() external view returns (address);
}

/// @dev Marker getter exposed by the deployed capital-flow pre-hook.
interface IDeployedCapitalFlowPreHook {
    // solhint-disable-next-line func-name-mixedcase
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32);
}

/// @title HyperCoreMultiMarketDeployedSetForkTest
/// @notice Pinned HyperEVM fork: a fresh HEAD PlasmaVault runs the DEPLOYED HyperCore order and balance fuses and hooks (the
///         deployed cancel fuse is installed and identity-checked, not executed) next to the new `HyperCoreMultiMarketOrderFuse`. HyperCore itself (precompiles, CoreWriter) is
///         mocked. Proves that the deployed hook reads the order record written by the new fuse, that the new fuse
///         admits four markets where the deployed order fuse rejects them, and that a deposit into a vault with
///         existing shares is priced on the value refreshed by the deployed hook. It does NOT prove that the new
///         fuse reads a transfer record written by the deployed fuse, nor any HyperCore behaviour.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite. The suite uses no
///      `vm.warp` / `vm.roll`: later orders only need a later mocked Core L1 block.
contract HyperCoreMultiMarketDeployedSetForkTest is Test {
    uint256 private constant FORK_BLOCK = 52_624_291;
    uint256 private constant MARKET_ID = 55;

    // Deployed set (ipor-abi mainnet/mainnet-hyperevm-fusion/addresses.json @ 75fa4d0).
    address private constant DEPLOYED_ORDER_FUSE = 0xC51a74b7c7299D90993B5162B0a64f5E3CEb132c;
    address private constant DEPLOYED_CANCEL_FUSE = 0x78c8Ba7B1899e86A7D865aF9d932C1F52DAB7F5c;
    address private constant DEPLOYED_BALANCE_FUSE = 0xac4e98210027313E25f1a4655096FFAd0d47b7F7;
    address private constant DEPLOYED_DEPOSIT_FUSE = 0x56460Eb21aFD387B9A05b9dC73ca4Ad64af4842b;
    address private constant DEPLOYED_MARGIN_FUSE = 0x374fc547610098a48E17686F43579b61A3512D66;
    address private constant DEPLOYED_SEND_FUSE = 0x01F14e0BD481269b3EaadA57e698fD904d45079b;
    address private constant DEPLOYED_BUILDER_FEE_FUSE = 0xa4476CF46C9CE9bC53704d1df11306a8269aF41b;
    address private constant DEPLOYED_CAPITAL_FLOW_PRE_HOOK = 0x3ef32a6005AadF9A696347e99c0Fc3C4Dafe344C;
    address private constant DEPLOYED_PENDING_ACTION_PRE_HOOK = 0xB4c7B646Ad0FF89D7fAF9Efc36550b062e72883e;
    address private constant DEPLOYED_PENDING_READER = 0x43bfe673E7305CDF6cfF85f38117563A41683305;
    address private constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address private constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;

    // Action assets (read index in comments): xyz:NVDA 110002 (10002), xyz:SOXL 110107 (10107),
    // para:TOTAL2 180000 (80000), native market 0 (0).
    uint32 private constant XYZ_NVDA = 110002;
    uint32 private constant XYZ_NVDA_READ = 10002;
    uint32 private constant XYZ_SOXL = 110107;
    uint32 private constant XYZ_SOXL_READ = 10107;
    uint32 private constant PARA_TOTAL2 = 180000;
    uint32 private constant PARA_TOTAL2_READ = 80000;
    uint32 private constant NATIVE_ASSET = 0;
    // xyz (bit 1) + para (bit 8).
    uint240 private constant DEX_BITMAP = 258;

    HyperCoreMockState private core;
    MockCoreWriter private coreWriter;
    PlasmaVault private vault;
    HyperCoreMultiMarketOrderFuse private newOrderFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(1_000);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        address oracle = address(new HyperCoreMultiMarketForkOracle());
        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: USDC,
                underlyingTokenName: "USDC",
                priceOracleMiddleware: oracle,
                atomist: TestAddresses.ATOMIST
            })
        );
        IporFusionAccessManager accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();

        newOrderFuse = new HyperCoreMultiMarketOrderFuse(MARKET_ID);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory toAdd = new address[](3);
        toAdd[0] = DEPLOYED_ORDER_FUSE;
        toAdd[1] = DEPLOYED_CANCEL_FUSE;
        toAdd[2] = address(newOrderFuse);
        PlasmaVaultHelper.addFusesToVault(vault, toAdd);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, DEPLOYED_BALANCE_FUSE);
        vm.stopPrank();

        _installDeployedHooks();
        _registerCoreMetadata();
        _grantSubstrates();

        deal(USDC, TestAddresses.USER, 1_000_000e6, true);
        vm.prank(TestAddresses.USER);
        IERC20(USDC).approve(address(vault), type(uint256).max);
    }

    // ---------------------------------------------------------------------
    // 1. Identity of the deployed set
    // ---------------------------------------------------------------------

    function testDeployedHyperCoreSetIdentity() public view {
        assertEq(block.chainid, 999, "HyperEVM mainnet");
        assertEq(block.number, FORK_BLOCK, "pinned block");

        address[7] memory fuses = [
            DEPLOYED_ORDER_FUSE,
            DEPLOYED_CANCEL_FUSE,
            DEPLOYED_BALANCE_FUSE,
            DEPLOYED_DEPOSIT_FUSE,
            DEPLOYED_MARGIN_FUSE,
            DEPLOYED_SEND_FUSE,
            DEPLOYED_BUILDER_FEE_FUSE
        ];
        for (uint256 i; i < fuses.length; ++i) {
            assertGt(fuses[i].code.length, 0, "fuse has code");
            assertEq(IDeployedHyperCoreFuse(fuses[i]).MARKET_ID(), MARKET_ID, "fuse market id");
            assertEq(IDeployedHyperCoreFuse(fuses[i]).VERSION(), fuses[i], "fuse VERSION is its own address");
        }

        assertEq(
            IDeployedCapitalFlowPreHook(DEPLOYED_CAPITAL_FLOW_PRE_HOOK).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "capital-flow hook marker"
        );
        assertEq(
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            keccak256("ipor.fusion.hypercore.CapitalFlowPreHook"),
            "marker constant"
        );
        assertGt(DEPLOYED_PENDING_ACTION_PRE_HOOK.code.length, 0, "pending-action hook has code");
        assertGt(DEPLOYED_PENDING_READER.code.length, 0, "pending reader has code");

        assertEq(IERC20Metadata(USDC).decimals(), 6, "USDC decimals");
        assertEq(ICoreDepositWallet(CORE_DEPOSIT_WALLET).token(), USDC, "wallet token is USDC");
    }

    // ---------------------------------------------------------------------
    // 2. New fuse admits four markets, deployed order fuse rejects them
    // ---------------------------------------------------------------------

    function testNewFuseNextToDeployedSetAdmitsFourMarketsAndDeployedOrderFuseRejects() public {
        _activateCore();
        _seedShareholder(1_000e6);

        uint32[4] memory assets = [XYZ_NVDA, XYZ_SOXL, PARA_TOTAL2, NATIVE_ASSET];
        uint64 orderBlock = core.getL1BlockNumber();

        // First order through the new fuse, at Core L1 block N.
        uint256 actionsBefore = coreWriter.actionsLength();
        _executeNewFuseOrder(assets[0], 1);
        assertEq(coreWriter.actionsLength(), actionsBefore + 1, "first order sent");
        assertEq(coreWriter.lastAction(), _expectedPayload(assets[0], 1), "first order payload");

        // The deployed hook reads the record written by the new fuse.
        vm.prank(TestAddresses.USER);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderInFlight.selector, orderBlock));
        vault.deposit(100e6, TestAddresses.USER);

        // Only the mocked L1 block moves.
        core.setL1BlockNumber(orderBlock + 1);
        vm.prank(TestAddresses.USER);
        vault.deposit(100e6, TestAddresses.USER);

        // The other three markets go through the new fuse in following L1 blocks.
        for (uint256 i = 1; i < assets.length; ++i) {
            core.setL1BlockNumber(orderBlock + 1 + uint64(i));
            actionsBefore = coreWriter.actionsLength();
            _executeNewFuseOrder(assets[i], uint128(i + 1));
            assertEq(coreWriter.actionsLength(), actionsBefore + 1, "order sent");
            assertEq(coreWriter.lastAction(), _expectedPayload(assets[i], uint128(i + 1)), "order payload");
        }

        // The same four orders through the deployed fuse revert: four PerpMarket grants.
        core.setL1BlockNumber(orderBlock + 10);
        for (uint256 i; i < assets.length; ++i) {
            actionsBefore = coreWriter.actionsLength();
            vm.expectRevert(
                abi.encodeWithSelector(HyperCoreOrderFuse.HyperCoreOrderFuseSingleMarketRequired.selector, uint256(4))
            );
            _executeDeployedFuseOrder(assets[i], uint128(10 + i));
            assertEq(coreWriter.actionsLength(), actionsBefore, "rejected order sent no action");
        }
    }

    // ---------------------------------------------------------------------
    // 3. Deposit priced on the value refreshed by the deployed hook
    // ---------------------------------------------------------------------

    function testDepositIsPricedOnTheValueRefreshedByTheDeployedHook() public {
        // First shareholder deposits before Core holds any value.
        uint256 firstShares = _seedShareholder(1_000e6);
        uint256 scale = firstShares / 1_000e6;
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 0, "no Core value yet");

        // Core state: spot 100, native 200, xyz 300, para 400, plus 999 on a dex that is not enabled.
        _activateCore();
        _setSpotUsdc(100e8);
        _setDexEquity(HyperCoreLib.NATIVE_PERP_DEX, 200e6);
        _setDexEquity(HyperCoreSupportedDexLib.XYZ_PERP_DEX, 300e6);
        _setDexEquity(HyperCoreSupportedDexLib.PARA_PERP_DEX, 400e6);
        _setDexEquity(HyperCoreSupportedDexLib.ABCD_PERP_DEX, 999e6);
        _setPositionsInBand();

        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(markets);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "base value written: every leg once, 1000");

        // xyz 300 -> 450 (within the jump limit), no refresh.
        _setDexEquity(HyperCoreSupportedDexLib.XYZ_PERP_DEX, 450e6);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "stored value is still the old one");

        uint256 supply = vault.totalSupply();
        uint256 expectedOnNewValue = Math.mulDiv(500e6, supply + scale, 1_000e6 + 1_150e6 + 1, Math.Rounding.Floor);
        uint256 onOldValue = Math.mulDiv(500e6, supply + scale, 1_000e6 + 1_000e6 + 1, Math.Rounding.Floor);
        assertTrue(expectedOnNewValue != onOldValue, "the two valuations price differently");

        vm.prank(TestAddresses.USER);
        uint256 minted = vault.deposit(500e6, TestAddresses.USER);

        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_150e6, "deployed hook refreshed market 55 to 1150");
        assertEq(minted, expectedOnNewValue, "shares priced on idle 1000 + market 1150");
        assertTrue(minted != onOldValue, "shares are not the ones the old value 1000 would give");
        assertEq(vault.totalSupply(), supply + minted, "supply grew by the minted shares");
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    function _installDeployedHooks() private {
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
        implementations[0] = DEPLOYED_PENDING_ACTION_PRE_HOOK;
        implementations[1] = DEPLOYED_PENDING_ACTION_PRE_HOOK;
        for (uint256 i = 2; i < 8; ++i) {
            implementations[i] = DEPLOYED_CAPITAL_FLOW_PRE_HOOK;
        }

        bytes32[][] memory substrates = new bytes32[][](8);
        for (uint256 i; i < 8; ++i) {
            substrates[i] = new bytes32[](0);
        }

        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _registerCoreMetadata() private {
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: CORE_DEPOSIT_WALLET,
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );

        _registerFromFixture(XYZ_NVDA_READ, HyperCoreHip3RawFixtures.perpAssetInfoXyzNvda());
        core.setMarkPx(XYZ_NVDA_READ, HyperCoreHip3RawFixtures.nvdaMarkPx());
        core.setOraclePx(XYZ_NVDA_READ, HyperCoreHip3RawFixtures.nvdaOraclePx());

        _registerFromFixture(XYZ_SOXL_READ, HyperCoreHip3RawFixtures.perpAssetInfoXyzSoxl());
        core.setMarkPx(XYZ_SOXL_READ, HyperCoreHip3RawFixtures.soxlMarkPx());
        core.setOraclePx(XYZ_SOXL_READ, HyperCoreHip3RawFixtures.soxlOraclePx());

        _registerFromFixture(PARA_TOTAL2_READ, HyperCoreHip3RawFixtures.perpAssetInfoParaTotal2());
        core.setMarkPx(PARA_TOTAL2_READ, 1_000_000);
        core.setOraclePx(PARA_TOTAL2_READ, 1_000_000);

        core.setPerpAssetInfo(
            0,
            HyperCoreMockState.PerpAssetInfo({
                coin: "BTC",
                marginTableId: 1,
                szDecimals: 5,
                maxLeverage: 40,
                onlyIsolated: false
            })
        );
        core.setMarkPx(0, 1_000_000);
        core.setOraclePx(0, 1_000_000);
    }

    function _registerFromFixture(uint32 readIndex_, bytes memory raw_) private {
        HyperCoreLib.PerpAssetInfo memory info = abi.decode(raw_, (HyperCoreLib.PerpAssetInfo));
        core.setPerpAssetInfo(
            readIndex_,
            HyperCoreMockState.PerpAssetInfo({
                coin: info.coin,
                marginTableId: info.marginTableId,
                szDecimals: info.szDecimals,
                maxLeverage: info.maxLeverage,
                onlyIsolated: info.onlyIsolated
            })
        );
    }

    function _grantSubstrates() private {
        bytes32[] memory subs = new bytes32[](6);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, USDC);
        subs[1] = HyperCoreSubstrateLib.encodePerpMarket(XYZ_NVDA, 1_000_000e6, false);
        subs[2] = HyperCoreSubstrateLib.encodePerpMarket(XYZ_SOXL, 1_000_000e6, false);
        subs[3] = HyperCoreSubstrateLib.encodePerpMarket(PARA_TOTAL2, 1_000_000e6, false);
        subs[4] = HyperCoreSubstrateLib.encodePerpMarket(NATIVE_ASSET, 1_000_000e6, false);
        subs[5] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.PerpDexIds, DEX_BITMAP);

        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault, MARKET_ID, NavJumpFloorFixture.withFloor(subs));
    }

    // ---------------------------------------------------------------------
    // Core mock helpers
    // ---------------------------------------------------------------------

    function _activateCore() private {
        core.setCoreUserExists(address(vault), true);
    }

    function _setSpotUsdc(uint64 totalWei_) private {
        core.setSpotBalance(
            address(vault),
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: totalWei_, hold: 0, entryNtl: 0})
        );
    }

    function _setDexEquity(uint32 dex_, int64 equityUsd6_) private {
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

    /// @dev Positions on the four markets; mark equals oracle for each, so the mark-vs-oracle band holds.
    function _setPositionsInBand() private {
        uint32[4] memory readIndexes = [XYZ_NVDA_READ, XYZ_SOXL_READ, PARA_TOTAL2_READ, 0];
        for (uint256 i; i < readIndexes.length; ++i) {
            core.setPosition(
                address(vault),
                readIndexes[i],
                HyperCoreMockState.Position({
                    szi: 1_000,
                    entryNtl: 100e6,
                    isolatedRawUsd: 0,
                    leverage: 5,
                    isIsolated: false
                })
            );
        }
    }

    function _seedShareholder(uint256 assets_) private returns (uint256 shares) {
        vm.prank(TestAddresses.USER);
        shares = vault.deposit(assets_, TestAddresses.USER);
    }

    // ---------------------------------------------------------------------
    // Order helpers
    // ---------------------------------------------------------------------

    function _orderData(uint32 asset_, uint128 cloid_) private pure returns (HyperCoreOrderFuseEnterData memory) {
        return
            HyperCoreOrderFuseEnterData({
                asset: asset_,
                isBuy: true,
                limitPx: 100e8,
                sz: 1e8,
                reduceOnly: false,
                tif: HyperCoreLib.TIF_IOC,
                cloid: cloid_
            });
    }

    function _expectedPayload(uint32 asset_, uint128 cloid_) private pure returns (bytes memory) {
        return HyperCoreLib.encodeLimitOrder(asset_, true, 100e8, 1e8, false, HyperCoreLib.TIF_IOC, cloid_);
    }

    function _executeNewFuseOrder(uint32 asset_, uint128 cloid_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(newOrderFuse),
            data: abi.encodeCall(HyperCoreMultiMarketOrderFuse.enter, (_orderData(asset_, cloid_)))
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    function _executeDeployedFuseOrder(uint32 asset_, uint128 cloid_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: DEPLOYED_ORDER_FUSE,
            data: abi.encodeCall(HyperCoreOrderFuse.enter, (_orderData(asset_, cloid_)))
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }
}
