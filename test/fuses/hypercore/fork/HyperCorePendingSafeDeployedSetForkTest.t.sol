// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

import {IPriceOracleMiddleware} from "../../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {IFuseCommon} from "../../../../contracts/fuses/IFuseCommon.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {
    HyperCoreCancelFuse,
    HyperCoreCancelFuseCancelByCloidData
} from "../../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";

import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "../mocks/MockCoreWriter.sol";
import {NavJumpFloorFixture} from "../HyperCoreNavJumpFloorFixture.sol";

import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../../test_helpers/TestAddresses.sol";

/// @dev Fixed $1 (8-decimal) price for every asset; native USDC is the only priced asset in this suite.
contract HyperCorePendingSafeForkOracle is IPriceOracleMiddleware {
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

/// @title HyperCorePendingSafeDeployedSetForkTest
/// @notice Pinned HyperEVM fork (IL-9778): a fresh HEAD PlasmaVault is wired with the DEPLOYED market-55 set
///         (order fuse, cancel fuse, balance fuse, capital-flow hook and the old pending-action hook) mixed with the
///         new code (`HyperCorePendingSafeExecutor`, `HyperCorePendingSafeActionPreHook`, the HEAD order and cancel
///         fuses). It proves that an incomplete configuration behaves as it does today: the window stays closed.
///         A fourth test is a control: the complete HEAD configuration passes a reduce-only order in the window.
///         HyperCore itself (precompiles, CoreWriter) is mocked, and the pending record is written with `vm.store`.
///         It does NOT prove any HyperCore behaviour.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite. The suite uses no
///      `vm.warp` / `vm.roll`: the record's `pendingUntil` lies in the future and the mocked L1 block is above its
///      enqueue block, so the record stays pending by time alone.
contract HyperCorePendingSafeDeployedSetForkTest is Test {
    uint256 private constant FORK_BLOCK = 52_895_745;
    uint256 private constant MARKET_ID = 55;

    // Deployed set (ITEM notes/live-check.md; ipor-abi mainnet/mainnet-hyperevm-fusion/addresses.json).
    address private constant DEPLOYED_DEPOSIT_FUSE = 0x56460Eb21aFD387B9A05b9dC73ca4Ad64af4842b;
    address private constant DEPLOYED_MARGIN_FUSE = 0x374fc547610098a48E17686F43579b61A3512D66;
    address private constant DEPLOYED_ORDER_FUSE = 0xC51a74b7c7299D90993B5162B0a64f5E3CEb132c;
    address private constant DEPLOYED_CANCEL_FUSE = 0x78c8Ba7B1899e86A7D865aF9d932C1F52DAB7F5c;
    address private constant DEPLOYED_SEND_FUSE = 0x01F14e0BD481269b3EaadA57e698fD904d45079b;
    address private constant DEPLOYED_BALANCE_FUSE = 0xac4e98210027313E25f1a4655096FFAd0d47b7F7;
    address private constant DEPLOYED_CAPITAL_FLOW_PRE_HOOK = 0x3ef32a6005AadF9A696347e99c0Fc3C4Dafe344C;
    address private constant DEPLOYED_PENDING_ACTION_PRE_HOOK = 0xB4c7B646Ad0FF89D7fAF9Efc36550b062e72883e;
    address private constant DEPLOYED_PENDING_READER = 0x43bfe673E7305CDF6cfF85f38117563A41683305;
    address private constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address private constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;

    uint256 private constant TRANSFER_CLASS = uint256(HyperCorePendingLib.ActionClass.Transfer);
    bytes32 private constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;

    // Native BTC perp (read index = action asset = 0).
    uint32 private constant NATIVE_ASSET = 0;
    // Short of 1.0 coin (szDecimals 5).
    int64 private constant SHORT_SZI = -100_000;
    uint128 private constant CLOID = 0x97780018;

    HyperCoreMockState private core;
    MockCoreWriter private coreWriter;
    PlasmaVault private vault;
    HyperCorePendingSafeExecutor private executor;
    HyperCorePendingSafeActionPreHook private newHook;
    HyperCoreOrderFuse private newOrderFuse;
    HyperCoreCancelFuse private newCancelFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(1_000);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        address oracle = address(new HyperCorePendingSafeForkOracle());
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

        executor = new HyperCorePendingSafeExecutor();
        newHook = new HyperCorePendingSafeActionPreHook(address(executor));
        newOrderFuse = new HyperCoreOrderFuse(MARKET_ID);
        newCancelFuse = new HyperCoreCancelFuse(MARKET_ID);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory toAdd = new address[](4);
        toAdd[0] = DEPLOYED_ORDER_FUSE;
        toAdd[1] = DEPLOYED_CANCEL_FUSE;
        toAdd[2] = address(newOrderFuse);
        toAdd[3] = address(newCancelFuse);
        PlasmaVaultHelper.addFusesToVault(vault, toAdd);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, DEPLOYED_BALANCE_FUSE);
        vm.stopPrank();

        _registerCoreMetadata();
        _grantSubstrates();

        core.setCoreUserExists(address(vault), true);
        core.setPosition(
            address(vault),
            NATIVE_ASSET,
            HyperCoreMockState.Position({
                szi: SHORT_SZI,
                entryNtl: 100e6,
                isolatedRawUsd: 0,
                leverage: 5,
                isIsolated: false
            })
        );

        // A time-settled Transfer record: pendingUntil in the future, class Transfer, no effect.
        vm.store(
            address(vault),
            PENDING_SLOT,
            bytes32(uint256(uint64(block.timestamp + 100)) | (TRANSFER_CLASS << 192))
        );
    }

    // ---------------------------------------------------------------------
    // Precondition: the deployed set is what the plan says it is
    // ---------------------------------------------------------------------

    function testDeployedSetHasCodeAndFusesAreMarket55() public view {
        assertEq(block.chainid, 999, "HyperEVM mainnet");
        assertEq(block.number, FORK_BLOCK, "pinned block");

        address[7] memory deployed = [
            DEPLOYED_DEPOSIT_FUSE,
            DEPLOYED_MARGIN_FUSE,
            DEPLOYED_ORDER_FUSE,
            DEPLOYED_CANCEL_FUSE,
            DEPLOYED_SEND_FUSE,
            DEPLOYED_BALANCE_FUSE,
            DEPLOYED_CAPITAL_FLOW_PRE_HOOK
        ];
        for (uint256 i; i < deployed.length; ++i) {
            assertGt(deployed[i].code.length, 0, "deployed address has code");
        }
        assertGt(DEPLOYED_PENDING_ACTION_PRE_HOOK.code.length, 0, "pending-action hook has code");
        assertGt(DEPLOYED_PENDING_READER.code.length, 0, "pending reader has code");

        // Only the fuses answer MARKET_ID; the hooks expose only run(bytes4).
        for (uint256 i; i < 6; ++i) {
            assertEq(IFuseCommon(deployed[i]).MARKET_ID(), MARKET_ID, "fuse market id");
        }

        // The window is open in the fixture: the record is pending.
        assertTrue(uint8(uint256(vm.load(address(vault), PENDING_SLOT)) >> 192) == 1, "Transfer record written");
    }

    // ---------------------------------------------------------------------
    // 1. Deployed order and cancel fuses + the new hook: the window stays closed
    // ---------------------------------------------------------------------

    function testDeployedFusesWithNewHookKeepTheWindowClosed() public {
        _installHooks(address(newHook));
        _grantExecutorRole();
        uint64 pendingUntil = _pendingUntil();

        // The deployed fuses carry no marker, so the entry contract rejects the whole batch, order or cancel alike.
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                DEPLOYED_ORDER_FUSE,
                HyperCoreOrderFuse.enter.selector
            )
        );
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _orderActions(DEPLOYED_ORDER_FUSE));

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                DEPLOYED_CANCEL_FUSE,
                HyperCoreCancelFuse.enterCancelByCloid.selector
            )
        );
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _cancelActions(DEPLOYED_CANCEL_FUSE));

        // Straight on the vault as the entry contract: the new hook lets `execute` through, the deployed fuse itself
        // refuses with HyperCoreActionPending (the old fuse code has no reduce-only exception).
        uint256 actionsBefore = coreWriter.actionsLength();
        vm.expectCall(DEPLOYED_ORDER_FUSE, abi.encodeCall(HyperCoreOrderFuse.enter, (_orderData())));
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(address(executor));
        vault.execute(_orderActions(DEPLOYED_ORDER_FUSE));

        vm.expectCall(DEPLOYED_CANCEL_FUSE, abi.encodeCall(HyperCoreCancelFuse.enterCancelByCloid, (_cancelData())));
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(address(executor));
        vault.execute(_cancelActions(DEPLOYED_CANCEL_FUSE));

        assertEq(coreWriter.actionsLength(), actionsBefore, "no CoreWriter action was sent");
    }

    // ---------------------------------------------------------------------
    // 2. New fuses + the deployed old hook: the window stays closed
    // ---------------------------------------------------------------------

    function testNewFusesWithDeployedOldHookKeepTheWindowClosed() public {
        _installHooks(DEPLOYED_PENDING_ACTION_PRE_HOOK);
        _grantExecutorRole();
        uint64 pendingUntil = _pendingUntil();
        uint256 actionsBefore = coreWriter.actionsLength();

        // The entry contract accepts the batch (both new fuses carry the marker), the vault runs the OLD hook, which
        // refuses `execute` in the window for every caller, the entry contract included.
        vm.expectCall(address(newOrderFuse), abi.encodeCall(HyperCoreOrderFuse.enter, (_orderData())), 0);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _orderActions(address(newOrderFuse)));

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _cancelActions(address(newCancelFuse)));

        assertEq(coreWriter.actionsLength(), actionsBefore, "no CoreWriter action was sent");
        assertEq(_pendingUntil(), pendingUntil, "the record is untouched");
    }

    // ---------------------------------------------------------------------
    // 3. Complete set, the entry contract holds no role: the vault refuses it
    // ---------------------------------------------------------------------

    function testCompleteSetWithoutRoleForEntryContractIsUnauthorized() public {
        _installHooks(address(newHook));
        // No _grantExecutorRole().
        uint256 actionsBefore = coreWriter.actionsLength();

        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, address(executor)));
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _orderActions(address(newOrderFuse)));

        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, address(executor)));
        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _cancelActions(address(newCancelFuse)));

        assertEq(coreWriter.actionsLength(), actionsBefore, "no CoreWriter action was sent");
    }

    // ---------------------------------------------------------------------
    // 4. Control: the complete HEAD configuration opens the window for a reduction
    // ---------------------------------------------------------------------

    function testCompleteSetPassesReduceOnlyOrderInTheWindow() public {
        _installHooks(address(newHook));
        _grantExecutorRole();
        uint64 pendingUntil = _pendingUntil();
        uint256 actionsBefore = coreWriter.actionsLength();

        vm.prank(TestAddresses.ALPHA);
        executor.execute(address(vault), _orderActions(address(newOrderFuse)));

        assertEq(coreWriter.actionsLength(), actionsBefore + 1, "the reduce-only order reached CoreWriter");
        assertEq(
            coreWriter.lastAction(),
            HyperCoreLib.encodeLimitOrder(NATIVE_ASSET, true, 100e8, 1e8, true, HyperCoreLib.TIF_IOC, CLOID),
            "reduce-only buy payload"
        );
        assertEq(_pendingUntil(), pendingUntil, "the transfer is still pending");

        // The same vault, same window: a direct ALPHA call on `execute` is still refused by the new hook.
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(TestAddresses.ALPHA);
        vault.execute(_orderActions(address(newOrderFuse)));
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    /// @dev `execute` and `updateMarketsBalances` -> `pendingHook_`; the six share-priced flows -> the deployed
    ///      capital-flow hook, as on the live vault.
    function _installHooks(address pendingHook_) private {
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
        implementations[0] = pendingHook_;
        implementations[1] = pendingHook_;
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

    /// @dev The atomist grants the entry contract ALPHA_ROLE with no execution delay.
    function _grantExecutorRole() private {
        IporFusionAccessManager accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        vm.prank(TestAddresses.ATOMIST);
        accessManager.grantRole(Roles.ALPHA_ROLE, address(executor), 0);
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
        core.setPerpAssetInfo(
            NATIVE_ASSET,
            HyperCoreMockState.PerpAssetInfo({
                coin: "BTC",
                marginTableId: 1,
                szDecimals: 5,
                maxLeverage: 40,
                onlyIsolated: false
            })
        );
        core.setMarkPx(NATIVE_ASSET, 1_000_000);
        core.setOraclePx(NATIVE_ASSET, 1_000_000);
    }

    function _grantSubstrates() private {
        bytes32[] memory subs = new bytes32[](2);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, USDC);
        subs[1] = HyperCoreSubstrateLib.encodePerpMarket(NATIVE_ASSET, 1_000_000e6, false);

        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault, MARKET_ID, NavJumpFloorFixture.withFloor(subs));
    }

    // ---------------------------------------------------------------------
    // Action helpers
    // ---------------------------------------------------------------------

    function _pendingUntil() private view returns (uint64) {
        return uint64(uint256(vm.load(address(vault), PENDING_SLOT)));
    }

    /// @dev Reduce-only buy against the short; the deployed and the new order fuse share the `enter` signature.
    function _orderData() private pure returns (HyperCoreOrderFuseEnterData memory) {
        return
            HyperCoreOrderFuseEnterData({
                asset: NATIVE_ASSET,
                isBuy: true,
                limitPx: 100e8,
                sz: 1e8,
                reduceOnly: true,
                tif: HyperCoreLib.TIF_IOC,
                cloid: CLOID
            });
    }

    function _cancelData() private pure returns (HyperCoreCancelFuseCancelByCloidData memory) {
        return HyperCoreCancelFuseCancelByCloidData({asset: NATIVE_ASSET, cloid: CLOID});
    }

    function _orderActions(address fuse_) private pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: fuse_, data: abi.encodeCall(HyperCoreOrderFuse.enter, (_orderData()))});
    }

    function _cancelActions(address fuse_) private pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: fuse_,
            data: abi.encodeCall(HyperCoreCancelFuse.enterCancelByCloid, (_cancelData()))
        });
    }
}
