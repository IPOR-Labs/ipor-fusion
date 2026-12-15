// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FusionFactory} from "../../../../contracts/factory/FusionFactory.sol";
import {FusionFactoryLogicLib} from "../../../../contracts/factory/lib/FusionFactoryLogicLib.sol";
import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {PriceOracleMiddlewareManager} from "../../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSendAssetData
} from "../../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {
    HyperCoreSpotOrderFuse,
    HyperCoreSpotOrderFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";

import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "../mocks/MockCoreWriter.sol";
import {NavJumpFloorFixture} from "../HyperCoreNavJumpFloorFixture.sol";
import {MutableValuePriceFeed} from "../../../managers/MutableValuePriceFeed.sol";

/// @dev Minimal view of the deployed HyperCore fuses (all of them expose the same two getters).
interface ISpotDeployedHyperCoreFuse {
    // solhint-disable-next-line func-name-mixedcase
    function MARKET_ID() external view returns (uint256);

    // solhint-disable-next-line func-name-mixedcase
    function VERSION() external view returns (address);
}

/// @dev Marker getter exposed by the deployed capital-flow pre-hook.
interface ISpotDeployedCapitalFlowPreHook {
    // solhint-disable-next-line func-name-mixedcase
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32);
}

/// @dev The deployed vault's governance and user entry points, declared locally so that this suite does not depend on
///      the HEAD vault ABI (Hooks V2 changes the HEAD one).
interface IDeployedVaultSurface {
    function setPreHookImplementations(
        bytes4[] calldata selectors_,
        address[] calldata implementations_,
        bytes32[][] calldata substrates_
    ) external;

    function addFuses(address[] calldata fuses_) external;

    function addBalanceFuse(uint256 marketId_, address fuse_) external;

    function grantMarketSubstrates(uint256 marketId_, bytes32[] calldata substrates_) external;

    function execute(FuseAction[] calldata calls_) external;

    function updateMarketsBalances(uint256[] calldata marketIds_) external;

    function getMarketSubstrates(uint256 marketId_) external view returns (bytes32[] memory);

    function totalAssetsInMarket(uint256 marketId_) external view returns (uint256);

    function deposit(uint256 assets_, address receiver_) external returns (uint256);

    function balanceOf(address account_) external view returns (uint256);
}

/// @dev Pre-hook that does nothing. Only used to take the deployed pending hook off `updateMarketsBalances` for one
///      check, so that the deployed balance fuse itself is reached while a record is open.
contract SpotForkNoopPreHook {
    function run(bytes4) external {}
}

/// @title HyperCoreSpotOrderDeployedSetForkTest
/// @notice IL-9771. Pinned HyperEVM fork on the DEPLOYED code: the vault is a clone of the deployed
///         FusionFactory template, the market-55 set is the deployed one (order, margin, send and balance fuses, the
///         capital-flow hook and the pending-action hook). Proves two things:
///         1. the new substrate types `SpotMarket` (8) and `SpotBalanceCap` (9) are invisible to the deployed code
///            (same Core payloads, values and revert data with and without them), and
///         2. the pending record written by the HEAD `HyperCoreSpotOrderFuse` is read correctly by the deployed hooks
///            and the deployed balance fuse, and the spot balance is priced by the deployed balance fuse.
///         HyperCore itself (precompiles, CoreWriter) is mocked, because a fork does not execute the precompiles. It
///         does NOT prove any HyperCore behaviour (fills, fees, scales); that is the mainnet stage.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite, so it may use
///      `vm.warp` and `vm.roll`. Uses nothing from HEAD that Hooks V2 (PR #65) removes: the deployed vault functions are
///      called through `IDeployedVaultSurface`.
contract HyperCoreSpotOrderDeployedSetForkTest is Test {
    uint256 private constant FORK_BLOCK = 53_252_598;
    uint256 private constant MARKET_ID = 55;

    address private constant FACTORY = 0x6bBc827F34b4e862d15215ABd4AC0E3886181665;

    // Deployed set (ipor-abi mainnet/mainnet-hyperevm-fusion/addresses.json; same addresses as the other deployed-set
    // fork suites).
    address private constant DEPLOYED_ORDER_FUSE = 0xC51a74b7c7299D90993B5162B0a64f5E3CEb132c;
    address private constant DEPLOYED_BALANCE_FUSE = 0xac4e98210027313E25f1a4655096FFAd0d47b7F7;
    address private constant DEPLOYED_DEPOSIT_FUSE = 0x56460Eb21aFD387B9A05b9dC73ca4Ad64af4842b;
    address private constant DEPLOYED_MARGIN_FUSE = 0x374fc547610098a48E17686F43579b61A3512D66;
    address private constant DEPLOYED_SEND_FUSE = 0x01F14e0BD481269b3EaadA57e698fD904d45079b;
    address private constant DEPLOYED_CANCEL_FUSE = 0x78c8Ba7B1899e86A7D865aF9d932C1F52DAB7F5c;
    address private constant DEPLOYED_BUILDER_FEE_FUSE = 0xa4476CF46C9CE9bC53704d1df11306a8269aF41b;
    address private constant DEPLOYED_CAPITAL_FLOW_PRE_HOOK = 0x3ef32a6005AadF9A696347e99c0Fc3C4Dafe344C;
    address private constant DEPLOYED_PENDING_ACTION_PRE_HOOK = 0xB4c7B646Ad0FF89D7fAF9Efc36550b062e72883e;
    address private constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address private constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    /// @dev Wrapped HYPE: the EVM asset of the HYPE `SpotToken` grant, the oracle price key.
    address private constant WHYPE = 0x5555555555555555555555555555555555555555;

    uint256 private constant DAO_FEE_PACKAGE = 0;
    uint32 private constant SPOT_INDEX = 107;
    uint64 private constant HYPE_TOKEN = 150;
    uint32 private constant SPOT_ASSET = 10_107;
    uint32 private constant NATIVE_ASSET = 0;

    HyperCoreMockState private core;
    MockCoreWriter private coreWriter;
    address private vault;
    address private accessManager;
    address private priceManager;
    HyperCoreSpotOrderFuse private spotFuse;
    MutableValuePriceFeed private hypeFeed;
    MutableValuePriceFeed private usdcFeed;

    address private owner = makeAddr("owner");
    address private atomist = makeAddr("atomist");
    address private alpha = makeAddr("alpha");
    address private fuseManager = makeAddr("fuseManager");
    address private user = makeAddr("user");

    /// @dev Everything the perp-only scenario observes, compared as one value.
    struct PerpOnlyTrace {
        bytes perpOrderPayload;
        bool depositInOrderWindowOk;
        bytes depositInOrderWindowRevert;
        uint256 sharesAfterOrderBlock;
        uint256 marketValueAfterDeposit;
        bytes marginPayload;
        uint256 marginSentAt;
        bool depositInMarginWindowOk;
        bytes depositInMarginWindowRevert;
        bool executeInMarginWindowOk;
        bytes executeInMarginWindowRevert;
        bytes sendPayload;
        uint256 sharesAfterSendWindow;
        uint256 marketValueAfterSend;
        uint256 coreActions;
    }

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(1_000);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        _cloneVault();
        _grantRoles();
        _configurePrices();
        _installDeployedHooks();

        spotFuse = new HyperCoreSpotOrderFuse(MARKET_ID);

        address[] memory fuses = new address[](4);
        fuses[0] = DEPLOYED_ORDER_FUSE;
        fuses[1] = DEPLOYED_MARGIN_FUSE;
        fuses[2] = DEPLOYED_SEND_FUSE;
        fuses[3] = address(spotFuse);
        vm.startPrank(fuseManager);
        IDeployedVaultSurface(vault).addFuses(fuses);
        IDeployedVaultSurface(vault).addBalanceFuse(MARKET_ID, DEPLOYED_BALANCE_FUSE);
        vm.stopPrank();

        _registerCoreMetadata();
        _grantPerpOnlySubstrates();

        deal(USDC, user, 1_000_000e6, true);
        vm.prank(user);
        IERC20(USDC).approve(vault, type(uint256).max);
        // First shareholder before Core holds any value.
        vm.prank(user);
        IDeployedVaultSurface(vault).deposit(1_000e6, user);
    }

    // ---------------------------------------------------------------------
    // 1. Identity of the deployed set
    // ---------------------------------------------------------------------

    function testDeployedSetAndClonedVaultIdentity() public view {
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
            assertEq(ISpotDeployedHyperCoreFuse(fuses[i]).MARKET_ID(), MARKET_ID, "fuse market id");
            assertEq(ISpotDeployedHyperCoreFuse(fuses[i]).VERSION(), fuses[i], "fuse VERSION is its own address");
        }

        assertEq(
            ISpotDeployedCapitalFlowPreHook(DEPLOYED_CAPITAL_FLOW_PRE_HOOK).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "capital-flow hook marker"
        );
        assertGt(DEPLOYED_PENDING_ACTION_PRE_HOOK.code.length, 0, "pending-action hook has code");

        // The vault is an EIP-1167 clone of the template that the deployed factory points to: deployed vault code,
        // not HEAD vault code.
        address template = FusionFactory(FACTORY).getBaseAddresses().plasmaVaultCoreBase;
        assertGt(template.code.length, 0, "template has code");
        assertEq(
            vault.code,
            abi.encodePacked(hex"363d3d373d3d3d363d73", template, hex"5af43d82803e903d91602b57fd5bf3"),
            "vault is a minimal proxy of the deployed template"
        );
        assertEq(IERC20(USDC).balanceOf(address(this)), 0, "USDC is the native HyperEVM USDC");
    }

    // ---------------------------------------------------------------------
    // 2. New substrate types are invisible to the deployed code
    // ---------------------------------------------------------------------

    function testDeployedCodeIgnoresSpotMarketAndSpotBalanceCapGrants() public {
        uint256 id = vm.snapshotState();
        PerpOnlyTrace memory without = _runPerpOnlyScenario();
        _assertPerpOnlyTrace(without);
        vm.revertToState(id);

        // Same scenario, same start state, but the vault now also carries the two new substrate types.
        uint256 perpOnlyCount = IDeployedVaultSurface(vault).getMarketSubstrates(MARKET_ID).length;
        _grantPerpOnlyPlusSpotTypes();
        bytes32[] memory granted = IDeployedVaultSurface(vault).getMarketSubstrates(MARKET_ID);
        assertEq(granted.length, perpOnlyCount + 2, "two new substrate words granted");
        assertEq(
            uint8(uint256(granted[granted.length - 2]) >> 248),
            HyperCoreSpotSubstrateLib.TYPE_SPOT_MARKET,
            "SpotMarket word is on the vault"
        );
        assertEq(
            uint8(uint256(granted[granted.length - 1]) >> 248),
            HyperCoreSpotSubstrateLib.TYPE_SPOT_BALANCE_CAP,
            "SpotBalanceCap word is on the vault"
        );
        PerpOnlyTrace memory withSpot = _runPerpOnlyScenario();
        _assertPerpOnlyTrace(withSpot);

        assertEq(abi.encode(withSpot), abi.encode(without), "deployed code reacts to the new substrate types");
    }

    // ---------------------------------------------------------------------
    // 3. HEAD spot fuse on the deployed vault next to the deployed hooks
    // ---------------------------------------------------------------------

    function testSpotBuyRecordIsReadByDeployedHooksAndBalanceFuse() public {
        _grantSpotSubstrates();
        core.setCoreUserExists(vault, true);
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 500e8);
        core.setL1BlockNumber(2_000);

        uint256 actionsBefore = coreWriter.actionsLength();
        uint64 orderBlock = core.getL1BlockNumber();
        uint256 sentAt = block.timestamp;
        _executeSpotOrder(true, 40e8, 1e8, 0x9771_0001);
        assertEq(coreWriter.actionsLength(), actionsBefore + 1, "one action sent");
        assertEq(
            coreWriter.lastAction(),
            HyperCoreLib.encodeLimitOrder(SPOT_ASSET, true, 40e8, 1e8, false, HyperCoreLib.TIF_IOC, 0x9771_0001),
            "buy payload"
        );

        // The deployed capital-flow hook refuses a deposit while the record is open (window 10 s).
        uint64 pendingUntil = uint64(sentAt + 10);
        (bool depositOk, bytes memory depositRevert) = _tryDeposit(100e6);
        assertFalse(depositOk, "deposit refused in the window");
        assertEq(
            depositRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil),
            "deposit refusal data"
        );

        // The deployed pending-action hook refuses an ordinary execute in the window.
        core.setL1BlockNumber(orderBlock + 1);
        (bool executeOk, bytes memory executeRevert) = _tryExecuteMargin();
        assertFalse(executeOk, "execute refused in the window");
        assertEq(
            executeRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil),
            "execute refusal data"
        );

        // The deployed balance fuse reports the value stored in the record, not the live value: change the live
        // value first, then reach the fuse through `updateMarketsBalances` with the pending hook taken off that one
        // selector.
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 460e8);
        _setSpotBalance(HYPE_TOKEN, 1e8);
        _takePendingHookOffUpdateMarketsBalances();
        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        vm.prank(atomist);
        IDeployedVaultSurface(vault).updateMarketsBalances(markets);
        assertEq(
            IDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID),
            500e6,
            "balance fuse returns the value stored in the record (500 USDC at order time)"
        );
        _restorePendingHookOnUpdateMarketsBalances();

        // After the window and a later Core block, the deployed hook closes the record and the deployed balance fuse
        // prices the HYPE balance with the oracle price (41 USD), not with the order price (40).
        vm.warp(sentAt + 11);
        core.setL1BlockNumber(orderBlock + 2);
        vm.prank(user);
        IDeployedVaultSurface(vault).deposit(100e6, user);
        assertEq(
            IDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID),
            501e6,
            "460 USDC + 1 HYPE at the oracle price 41"
        );

        // The record is closed: the next spot order (the sell) is admitted and sent.
        core.setL1BlockNumber(orderBlock + 3);
        actionsBefore = coreWriter.actionsLength();
        _executeSpotOrder(false, 41e8, 1e8, 0x9771_0002);
        assertEq(coreWriter.actionsLength(), actionsBefore + 1, "sell sent after the record closed");
        assertEq(
            coreWriter.lastAction(),
            HyperCoreLib.encodeLimitOrder(SPOT_ASSET, false, 41e8, 1e8, false, HyperCoreLib.TIF_IOC, 0x9771_0002),
            "sell payload"
        );
    }

    // ---------------------------------------------------------------------
    // Perp-only scenario (runs on deployed code only)
    // ---------------------------------------------------------------------

    function _runPerpOnlyScenario() private returns (PerpOnlyTrace memory t) {
        core.setCoreUserExists(vault, true);
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 500e8);
        core.setL1BlockNumber(5_000);
        uint64 orderBlock = core.getL1BlockNumber();
        uint256 actionsBefore = coreWriter.actionsLength();

        // Perp order through the deployed order fuse.
        _execute(
            DEPLOYED_ORDER_FUSE,
            abi.encodeCall(
                HyperCoreOrderFuse.enter,
                (
                    HyperCoreOrderFuseEnterData({
                        asset: NATIVE_ASSET,
                        isBuy: true,
                        limitPx: 100e8,
                        sz: 1e8,
                        reduceOnly: false,
                        tif: HyperCoreLib.TIF_IOC,
                        cloid: 0x9771_0101
                    })
                )
            )
        );
        t.perpOrderPayload = coreWriter.lastAction();

        // In the order's Core block the deployed capital-flow hook refuses a deposit (a perp order opens no record).
        (t.depositInOrderWindowOk, t.depositInOrderWindowRevert) = _tryDeposit(100e6);

        // A later Core block: the deposit goes through the deployed hook and refreshes the deployed balance fuse.
        core.setL1BlockNumber(orderBlock + 1);
        uint256 sharesBefore = IDeployedVaultSurface(vault).balanceOf(user);
        vm.prank(user);
        IDeployedVaultSurface(vault).deposit(100e6, user);
        t.sharesAfterOrderBlock = IDeployedVaultSurface(vault).balanceOf(user) - sharesBefore;
        t.marketValueAfterDeposit = IDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID);

        // Margin fuse (reads grants, writes a transfer record).
        _execute(
            DEPLOYED_MARGIN_FUSE,
            abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData({usd6: 10e6, toPerp: true})))
        );
        t.marginPayload = coreWriter.lastAction();
        t.marginSentAt = block.timestamp;
        // While the margin record is open the deployed hooks refuse both a deposit and an ordinary execute.
        (t.depositInMarginWindowOk, t.depositInMarginWindowRevert) = _tryDeposit(100e6);
        (t.executeInMarginWindowOk, t.executeInMarginWindowRevert) = _tryExecuteMargin();

        // After the margin window: send fuse (self send spot -> native perp, reads token, cap and destination grants).
        vm.warp(block.timestamp + 10);
        core.setL1BlockNumber(orderBlock + 2);
        _execute(
            DEPLOYED_SEND_FUSE,
            abi.encodeCall(
                HyperCoreSendFuse.enterSendAsset,
                (
                    HyperCoreSendFuseSendAssetData({
                        destination: vault,
                        sourceDex: HyperCoreLib.SPOT_DEX,
                        destinationDex: HyperCoreLib.NATIVE_PERP_DEX,
                        tokenIndex: HyperCoreLib.USDC_TOKEN,
                        amountWei: 10e8
                    })
                )
            )
        );
        t.sendPayload = coreWriter.lastAction();

        vm.warp(block.timestamp + 10);
        core.setL1BlockNumber(orderBlock + 3);
        sharesBefore = IDeployedVaultSurface(vault).balanceOf(user);
        vm.prank(user);
        IDeployedVaultSurface(vault).deposit(100e6, user);
        t.sharesAfterSendWindow = IDeployedVaultSurface(vault).balanceOf(user) - sharesBefore;
        t.marketValueAfterSend = IDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID);
        t.coreActions = coreWriter.actionsLength() - actionsBefore;
    }

    /// @dev Concrete expectations, so that the "same with and without" comparison cannot pass on two empty traces.
    function _assertPerpOnlyTrace(PerpOnlyTrace memory t_) private view {
        assertEq(
            t_.perpOrderPayload,
            HyperCoreLib.encodeLimitOrder(NATIVE_ASSET, true, 100e8, 1e8, false, HyperCoreLib.TIF_IOC, 0x9771_0101),
            "perp order payload"
        );
        assertFalse(t_.depositInOrderWindowOk, "deposit refused in the order block");
        assertEq(
            t_.depositInOrderWindowRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderInFlight.selector, uint64(5_000)),
            "deposit refusal data in the order block"
        );
        assertGt(t_.sharesAfterOrderBlock, 0, "deposit minted shares");
        assertEq(t_.marketValueAfterDeposit, 500e6, "deployed balance fuse value after the deposit (500 USDC)");
        assertEq(t_.marginPayload, HyperCoreLib.encodeUsdClassTransfer(10e6, true), "margin payload");
        // Default transfer window of the deployed margin fuse: 2 seconds.
        bytes memory pendingRefusal = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            uint64(t_.marginSentAt + 2)
        );
        assertFalse(t_.depositInMarginWindowOk, "deposit refused in the margin window");
        assertEq(t_.depositInMarginWindowRevert, pendingRefusal, "deposit refusal data in the margin window");
        assertFalse(t_.executeInMarginWindowOk, "execute refused in the margin window");
        assertEq(t_.executeInMarginWindowRevert, pendingRefusal, "execute refusal data in the margin window");
        assertEq(
            t_.sendPayload,
            HyperCoreLib.encodeSendAsset(
                vault,
                address(0),
                HyperCoreLib.SPOT_DEX,
                HyperCoreLib.NATIVE_PERP_DEX,
                HyperCoreLib.USDC_TOKEN,
                10e8
            ),
            "send payload"
        );
        assertGt(t_.sharesAfterSendWindow, 0, "deposit after the send window minted shares");
        assertEq(t_.marketValueAfterSend, 500e6, "deployed balance fuse value after the send window");
        assertEq(t_.coreActions, 3, "three Core actions: order, margin, send");
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    function _cloneVault() private {
        FusionFactoryLogicLib.FusionInstance memory instance = FusionFactory(FACTORY).clone(
            "IL-9771 fork",
            "IL9771",
            USDC,
            0,
            owner,
            DAO_FEE_PACKAGE
        );
        vault = instance.plasmaVault;
        accessManager = instance.accessManager;
        priceManager = instance.priceManager;
    }

    function _grantRoles() private {
        vm.startPrank(owner);
        IporFusionAccessManager(accessManager).grantRole(Roles.ATOMIST_ROLE, atomist, 0);
        IporFusionAccessManager(accessManager).grantRole(Roles.PRE_HOOKS_MANAGER_ROLE, atomist, 0);
        vm.stopPrank();

        vm.startPrank(atomist);
        IporFusionAccessManager(accessManager).grantRole(Roles.ALPHA_ROLE, alpha, 0);
        IporFusionAccessManager(accessManager).grantRole(Roles.FUSE_MANAGER_ROLE, fuseManager, 0);
        IporFusionAccessManager(accessManager).grantRole(Roles.WHITELIST_ROLE, user, 0);
        IporFusionAccessManager(accessManager).grantRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, atomist, 0);
        IporFusionAccessManager(accessManager).grantRole(Roles.PRICE_ORACLE_MIDDLEWARE_MANAGER_ROLE, atomist, 0);
        vm.stopPrank();
    }

    /// @dev Prices of USDC (1) and WHYPE (41) in the clone's own price manager.
    function _configurePrices() private {
        usdcFeed = new MutableValuePriceFeed(1e18);
        hypeFeed = new MutableValuePriceFeed(41e18);
        address[] memory assets = new address[](2);
        assets[0] = USDC;
        assets[1] = WHYPE;
        address[] memory sources = new address[](2);
        sources[0] = address(usdcFeed);
        sources[1] = address(hypeFeed);
        vm.prank(atomist);
        PriceOracleMiddlewareManager(priceManager).setAssetsPriceSources(assets, sources);
    }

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

        vm.prank(atomist);
        IDeployedVaultSurface(vault).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _takePendingHookOffUpdateMarketsBalances() private {
        _setUpdateMarketsBalancesHook(address(new SpotForkNoopPreHook()));
    }

    function _restorePendingHookOnUpdateMarketsBalances() private {
        _setUpdateMarketsBalancesHook(DEPLOYED_PENDING_ACTION_PRE_HOOK);
    }

    function _setUpdateMarketsBalancesHook(address hook_) private {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](1);
        implementations[0] = hook_;
        bytes32[][] memory substrates = new bytes32[][](1);
        substrates[0] = new bytes32[](0);
        vm.prank(atomist);
        IDeployedVaultSurface(vault).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _registerCoreMetadata() private {
        // Token 150 (HYPE) and pair 107 come from the mock defaults (mainnet fixtures); USDC needs the deposit wallet
        // as its EVM contract, like on mainnet.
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
        core.setMarkPx(NATIVE_ASSET, 1_000_000);
        core.setOraclePx(NATIVE_ASSET, 1_000_000);
    }

    /// @dev The perp-only configuration of the deployed set: one perp market, USDC, send cap, self destination,
    ///      transfer cap, plus the explicit NAV floor the HEAD valuation requires.
    function _perpOnlySubstrates() private view returns (bytes32[] memory) {
        bytes32[] memory subs = new bytes32[](5);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, USDC);
        subs[1] = HyperCoreSubstrateLib.encodePerpMarket(NATIVE_ASSET, 1_000_000e6, false);
        subs[2] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, 1_000_000e8);
        subs[3] = HyperCoreSubstrateLib.encodeDestination(vault);
        subs[4] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6, 100e6);
        return NavJumpFloorFixture.withFloor(subs);
    }

    function _grantPerpOnlySubstrates() private {
        _replaceSubstrates(_perpOnlySubstrates());
    }

    /// @dev Perp-only configuration plus the two new types: `SpotMarket(107)` and `SpotBalanceCap(HYPE)`.
    function _grantPerpOnlyPlusSpotTypes() private {
        _replaceSubstrates(_appendSpotTypes(_perpOnlySubstrates()));
    }

    /// @dev Perp-only configuration plus the HYPE token (the oracle key of the base token) and the two new types.
    function _grantSpotSubstrates() private {
        bytes32[] memory base = _perpOnlySubstrates();
        bytes32[] memory withToken = new bytes32[](base.length + 1);
        for (uint256 i; i < base.length; ++i) {
            withToken[i] = base[i];
        }
        withToken[base.length] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, WHYPE);
        _replaceSubstrates(_appendSpotTypes(withToken));
    }

    function _appendSpotTypes(bytes32[] memory subs_) private pure returns (bytes32[] memory out) {
        out = new bytes32[](subs_.length + 2);
        for (uint256 i; i < subs_.length; ++i) {
            out[i] = subs_[i];
        }
        out[subs_.length] = HyperCoreSpotSubstrateLib.encodeSpotMarket(SPOT_INDEX, 100e6, 500, 10);
        out[subs_.length + 1] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, 1_000e6);
    }

    /// @dev `grantMarketSubstrates` replaces the whole substrate list of the market.
    function _replaceSubstrates(bytes32[] memory subs_) private {
        vm.prank(fuseManager);
        IDeployedVaultSurface(vault).grantMarketSubstrates(MARKET_ID, subs_);
    }

    // ---------------------------------------------------------------------
    // Call helpers
    // ---------------------------------------------------------------------

    function _setSpotBalance(uint64 token_, uint64 totalWei_) private {
        core.setSpotBalance(vault, token_, HyperCoreMockState.SpotBalance({total: totalWei_, hold: 0, entryNtl: 0}));
    }

    function _execute(address fuse_, bytes memory data_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: fuse_, data: data_});
        vm.prank(alpha);
        IDeployedVaultSurface(vault).execute(actions);
    }

    function _executeSpotOrder(bool isBuy_, uint64 limitPx_, uint64 sz_, uint128 cloid_) private {
        _execute(
            address(spotFuse),
            abi.encodeCall(
                HyperCoreSpotOrderFuse.enter,
                (
                    HyperCoreSpotOrderFuseEnterData({
                        spotIndex: SPOT_INDEX,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        cloid: cloid_
                    })
                )
            )
        );
    }

    function _tryDeposit(uint256 assets_) private returns (bool ok_, bytes memory returnData_) {
        vm.prank(user);
        (ok_, returnData_) = vault.call(abi.encodeCall(IDeployedVaultSurface.deposit, (assets_, user)));
    }

    /// @dev An `execute` of a margin move; the hook runs before the fuse, so the refusal is the hook's.
    function _tryExecuteMargin() private returns (bool ok_, bytes memory returnData_) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: DEPLOYED_MARGIN_FUSE,
            data: abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData({usd6: 1e6, toPerp: true})))
        });
        vm.prank(alpha);
        (ok_, returnData_) = vault.call(abi.encodeCall(IDeployedVaultSurface.execute, (actions)));
    }
}
