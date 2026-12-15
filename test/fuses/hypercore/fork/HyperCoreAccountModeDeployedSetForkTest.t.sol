// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FusionFactory} from "../../../../contracts/factory/FusionFactory.sol";
import {FusionFactoryLogicLib} from "../../../../contracts/factory/lib/FusionFactoryLogicLib.sol";
import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {PriceOracleMiddlewareManager} from "../../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {HyperCoreAccountModeFuse} from "../../../../contracts/fuses/hypercore/HyperCoreAccountModeFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {IHyperCorePendingSafeFuse} from "../../../../contracts/interfaces/IHyperCorePendingSafeFuse.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";

import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {NavJumpFloorFixture} from "../HyperCoreNavJumpFloorFixture.sol";
import {MutableValuePriceFeed} from "../../../managers/MutableValuePriceFeed.sol";

import {IAccountModeDeployedFuse} from "./interfaces/IAccountModeDeployedFuse.sol";
import {IAccountModeDeployedCapitalFlowPreHook} from "./interfaces/IAccountModeDeployedCapitalFlowPreHook.sol";
import {IAccountModeDeployedVaultSurface} from "./interfaces/IAccountModeDeployedVaultSurface.sol";

/// @dev Pre-hook that does nothing. Only used to take the deployed pending hook off `updateMarketsBalances` for one
///      check, so that the deployed balance fuse itself is reached while a record is open.
contract AccountModeForkNoopPreHook {
    function run(bytes4) external {}
}

/// @title HyperCoreAccountModeDeployedSetForkTest
/// @notice Pinned HyperEVM fork on the DEPLOYED code: the vault is a clone of the deployed FusionFactory template, the
///         market-55 set is the deployed one (margin, send and balance fuses, the capital-flow hook and the
///         pending-action hook), and `HyperCoreAccountModeFuse` from the working tree is added to it. The CoreWriter
///         contract at `0x3333...3333` is the real one (it has bytecode on HyperEVM), so the test proves the bytes on
///         the wire: the real contract emits `RawAction` with exactly the expected 68-byte payload. It also proves
///         that the record the fuse writes is read correctly by the deployed hooks and the deployed balance fuse, and
///         that in an open window both the deployed pending hook and the pending-safe entry contract refuse the fuse.
///         HyperCore itself (the read precompiles) is mocked, because a fork does not execute them. It does NOT prove
///         that Core applies the action; that is the mainnet stage.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite, so it may use
///      `vm.warp` and `vm.roll`. The deployed vault functions are called through
///      `IAccountModeDeployedVaultSurface`.
contract HyperCoreAccountModeDeployedSetForkTest is Test {
    uint256 private constant FORK_BLOCK = 53_360_000;
    uint256 private constant MARKET_ID = 55;

    address private constant FACTORY = 0x6bBc827F34b4e862d15215ABd4AC0E3886181665;
    address private constant CORE_WRITER = 0x3333333333333333333333333333333333333333;

    // Deployed set (same addresses as the other deployed-set fork suites).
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

    uint256 private constant DAO_FEE_PACKAGE = 0;
    uint32 private constant NATIVE_ASSET = 0;

    bytes32 private constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;
    uint256 private constant TRANSFER_CLASS = uint256(HyperCorePendingLib.ActionClass.Transfer);

    /// @dev `keccak256("RawAction(address,bytes)")`: the event of the real CoreWriter (the user is the first topic).
    bytes32 private constant RAW_ACTION_TOPIC = keccak256("RawAction(address,bytes)");

    HyperCoreMockState private core;
    address private vault;
    address private accessManager;
    address private priceManager;
    HyperCoreAccountModeFuse private modeFuse;
    HyperCorePendingSafeExecutor private executor;

    address private owner = makeAddr("owner");
    address private atomist = makeAddr("atomist");
    address private alpha = makeAddr("alpha");
    address private fuseManager = makeAddr("fuseManager");
    address private user = makeAddr("user");

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        // Read precompiles are mocked; the CoreWriter is NOT etched: the real contract is used.
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(1_000);

        _cloneVault();
        _grantRoles();
        _configurePrices();
        _installDeployedHooks();

        modeFuse = new HyperCoreAccountModeFuse(MARKET_ID);
        executor = new HyperCorePendingSafeExecutor();

        address[] memory fuses = new address[](3);
        fuses[0] = DEPLOYED_MARGIN_FUSE;
        fuses[1] = DEPLOYED_SEND_FUSE;
        fuses[2] = address(modeFuse);
        vm.startPrank(fuseManager);
        IAccountModeDeployedVaultSurface(vault).addFuses(fuses);
        IAccountModeDeployedVaultSurface(vault).addBalanceFuse(MARKET_ID, DEPLOYED_BALANCE_FUSE);
        vm.stopPrank();

        _registerCoreMetadata();
        _grantSubstrates();

        deal(USDC, user, 1_000_000e6, true);
        vm.prank(user);
        IERC20(USDC).approve(vault, type(uint256).max);
        // First shareholder before Core holds any value.
        vm.prank(user);
        IAccountModeDeployedVaultSurface(vault).deposit(1_000e6, user);
    }

    // ---------------------------------------------------------------------
    // 1. Preconditions
    // ---------------------------------------------------------------------

    function testCoreWriterIsTheRealContractAndDeployedSetHasCode() public view {
        assertEq(block.chainid, 999, "HyperEVM mainnet");
        assertEq(block.number, FORK_BLOCK, "pinned block");

        // The real CoreWriter has bytecode on HyperEVM and is not the test double.
        assertGt(CORE_WRITER.code.length, 0, "CoreWriter has code");
        assertEq(CORE_WRITER.code.length, 544, "CoreWriter bytecode is the real 544-byte contract");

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
            assertEq(IAccountModeDeployedFuse(fuses[i]).MARKET_ID(), MARKET_ID, "fuse market id");
            assertEq(IAccountModeDeployedFuse(fuses[i]).VERSION(), fuses[i], "fuse VERSION is its own address");
        }

        assertEq(
            IAccountModeDeployedCapitalFlowPreHook(DEPLOYED_CAPITAL_FLOW_PRE_HOOK).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "capital-flow hook marker"
        );
        assertGt(DEPLOYED_PENDING_ACTION_PRE_HOOK.code.length, 0, "pending-action hook has code");

        // The vault is an EIP-1167 clone of the template the deployed factory points to: deployed vault code.
        address template = FusionFactory(FACTORY).getBaseAddresses().plasmaVaultCoreBase;
        assertGt(template.code.length, 0, "template has code");
        assertEq(
            vault.code,
            abi.encodePacked(hex"363d3d373d3d3d363d73", template, hex"5af43d82803e903d91602b57fd5bf3"),
            "vault is a minimal proxy of the deployed template"
        );

        assertEq(modeFuse.MARKET_ID(), MARKET_ID, "new fuse market id");
    }

    // ---------------------------------------------------------------------
    // 2. execute passes, the real CoreWriter emits the expected bytes, deployed hooks read the record
    // ---------------------------------------------------------------------

    function testEnterEmitsExpectedRawActionFromRealCoreWriterAndDeployedHooksReadTheRecord() public {
        core.setCoreUserExists(vault, true);
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 500e8);
        core.setL1BlockNumber(2_000);
        uint64 orderBlock = core.getL1BlockNumber();
        uint256 sentAt = block.timestamp;

        vm.recordLogs();
        _execute(address(modeFuse), abi.encodeCall(HyperCoreAccountModeFuse.enter, ()));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Exactly one log from the real CoreWriter, with the bytes on the wire: 0x01 | 0x000010 | vault | 1.
        bytes memory expected = bytes.concat(hex"01000010", bytes32(uint256(uint160(vault))), bytes32(uint256(1)));
        assertEq(expected.length, 68, "payload is 68 bytes");
        assertEq(expected, HyperCoreLib.encodeSetAbstractionDisabled(vault), "hard-coded bytes equal the encoder");

        uint256 coreWriterLogs;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != CORE_WRITER) continue;
            ++coreWriterLogs;
            assertEq(logs[i].topics.length, 2, "RawAction has the signature and the user topics");
            assertEq(logs[i].topics[0], RAW_ACTION_TOPIC, "RawAction topic");
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(vault))), "user topic is the vault");
            assertEq(logs[i].data, abi.encode(expected), "RawAction data is the expected payload");
        }
        assertEq(coreWriterLogs, 1, "exactly one CoreWriter log");

        // The record: transfer class, action 16, hash of the payload, window of 2 seconds.
        uint64 pendingUntil = uint64(sentAt + 2);
        uint256 word0 = uint256(vm.load(vault, PENDING_SLOT));
        assertEq(uint64(word0), pendingUntil, "pendingUntil");
        assertEq(uint8(word0 >> 192), uint8(TRANSFER_CLASS), "transfer class");
        assertEq(
            uint24(uint256(vm.load(vault, bytes32(uint256(PENDING_SLOT) + 1))) >> 64),
            uint24(16),
            "record carries action id 16"
        );
        assertEq(
            vm.load(vault, bytes32(uint256(PENDING_SLOT) + 2)),
            keccak256(expected),
            "record carries payload hash"
        );

        // The deployed capital-flow hook refuses a deposit in the window.
        (bool depositOk, bytes memory depositRevert) = _tryDeposit(100e6);
        assertFalse(depositOk, "deposit refused in the window");
        assertEq(
            depositRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil),
            "deposit refusal data"
        );

        // The margin fuse checks the open record itself, so this call alone does not prove the hook: it refuses with
        // the same data from inside the fuse.
        core.setL1BlockNumber(orderBlock + 1);
        (bool executeOk, bytes memory executeRevert) = _tryExecuteMargin();
        assertFalse(executeOk, "execute refused in the window");
        assertEq(
            executeRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil),
            "execute refusal data"
        );

        // An empty batch runs no fuse, so only the deployed pending-action hook can refuse it.
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(alpha);
        IAccountModeDeployedVaultSurface(vault).execute(new FuseAction[](0));

        // The deployed balance fuse reports the value stored in the record, not the live value.
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 460e8);
        _setUpdateMarketsBalancesHook(address(new AccountModeForkNoopPreHook()));
        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        vm.prank(atomist);
        IAccountModeDeployedVaultSurface(vault).updateMarketsBalances(markets);
        assertEq(
            IAccountModeDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID),
            500e6,
            "balance fuse returns the value stored in the record (500 USDC at send time)"
        );
        _setUpdateMarketsBalancesHook(DEPLOYED_PENDING_ACTION_PRE_HOOK);

        // After the window and a later Core block the deployed hook closes the record and the deposit goes through.
        vm.warp(sentAt + 3);
        core.setL1BlockNumber(orderBlock + 2);
        vm.prank(user);
        IAccountModeDeployedVaultSurface(vault).deposit(100e6, user);
        assertEq(
            IAccountModeDeployedVaultSurface(vault).totalAssetsInMarket(MARKET_ID),
            460e6,
            "after the window the live value (460 USDC) is read again"
        );
        assertEq(
            uint24(uint256(vm.load(vault, bytes32(uint256(PENDING_SLOT) + 1))) >> 64),
            uint24(0),
            "the deployed hook closed the record"
        );
    }

    // ---------------------------------------------------------------------
    // 3. Open window of another transfer: the deployed hook and the entry contract refuse
    // ---------------------------------------------------------------------

    function testOpenWindowIsRefusedByDeployedHookAndByEntryContract() public {
        core.setCoreUserExists(vault, true);
        _setSpotBalance(HyperCoreLib.USDC_TOKEN, 500e8);
        core.setL1BlockNumber(2_000);

        // A time-settled transfer record of another action, as in the pending-safe suites.
        uint64 pendingUntil = uint64(block.timestamp + 100);
        vm.store(vault, PENDING_SLOT, bytes32(uint256(pendingUntil) | (TRANSFER_CLASS << 192)));

        // The entry contract holds the role, so only the marker check can stop the batch.
        vm.prank(atomist);
        IporFusionAccessManager(accessManager).grantRole(Roles.ALPHA_ROLE, address(executor), 0);

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(modeFuse), data: abi.encodeCall(HyperCoreAccountModeFuse.enter, ())});

        // The fuse does not answer the pending-safe marker.
        (bool markerOk, ) = address(modeFuse).staticcall(
            abi.encodeCall(IHyperCorePendingSafeFuse.isHyperCorePendingSafe, (HyperCoreAccountModeFuse.enter.selector))
        );
        assertFalse(markerOk, "the fuse has no pending-safe marker");

        vm.recordLogs();

        // 1. Direct execute: the deployed pending-action hook refuses. The mode fuse checks the record itself, so an
        //    empty batch (no fuse runs) shows that the hook alone refuses too.
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(alpha);
        IAccountModeDeployedVaultSurface(vault).execute(actions);

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(alpha);
        IAccountModeDeployedVaultSurface(vault).execute(new FuseAction[](0));

        // 2. Through the entry contract: it refuses the batch before the vault is called.
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(modeFuse),
                HyperCoreAccountModeFuse.enter.selector
            )
        );
        vm.prank(alpha);
        executor.execute(vault, actions);

        // 3. The entry contract acting as the direct caller of the vault is refused by the deployed hook too; the
        //    empty batch runs no fuse, so the hook is the only possible source of the refusal.
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(address(executor));
        IAccountModeDeployedVaultSurface(vault).execute(actions);

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vm.prank(address(executor));
        IAccountModeDeployedVaultSurface(vault).execute(new FuseAction[](0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != CORE_WRITER, "no CoreWriter log was emitted");
        }
        assertEq(uint64(uint256(vm.load(vault, PENDING_SLOT))), pendingUntil, "the record is untouched");
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    function _cloneVault() private {
        FusionFactoryLogicLib.FusionInstance memory instance = FusionFactory(FACTORY).clone(
            "Account mode fork",
            "ACCMODE",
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

    /// @dev Price of USDC (1) in the clone's own price manager.
    function _configurePrices() private {
        MutableValuePriceFeed usdcFeed = new MutableValuePriceFeed(1e18);
        address[] memory assets = new address[](1);
        assets[0] = USDC;
        address[] memory sources = new address[](1);
        sources[0] = address(usdcFeed);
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
        IAccountModeDeployedVaultSurface(vault).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _setUpdateMarketsBalancesHook(address hook_) private {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](1);
        implementations[0] = hook_;
        bytes32[][] memory substrates = new bytes32[][](1);
        substrates[0] = new bytes32[](0);
        vm.prank(atomist);
        IAccountModeDeployedVaultSurface(vault).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _registerCoreMetadata() private {
        // USDC needs the deposit wallet as its EVM contract, like on mainnet.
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

    /// @dev The configuration of the deployed set: one perp market, USDC, send cap, self destination, transfer cap,
    ///      plus the explicit NAV floor the valuation requires.
    function _grantSubstrates() private {
        bytes32[] memory subs = new bytes32[](5);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, USDC);
        subs[1] = HyperCoreSubstrateLib.encodePerpMarket(NATIVE_ASSET, 1_000_000e6, false);
        subs[2] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, 1_000_000e8);
        subs[3] = HyperCoreSubstrateLib.encodeDestination(vault);
        subs[4] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6, 100e6);
        vm.prank(fuseManager);
        IAccountModeDeployedVaultSurface(vault).grantMarketSubstrates(MARKET_ID, NavJumpFloorFixture.withFloor(subs));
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
        IAccountModeDeployedVaultSurface(vault).execute(actions);
    }

    function _tryDeposit(uint256 assets_) private returns (bool ok_, bytes memory returnData_) {
        vm.prank(user);
        (ok_, returnData_) = vault.call(abi.encodeCall(IAccountModeDeployedVaultSurface.deposit, (assets_, user)));
    }

    /// @dev An `execute` of a margin move; the hook runs before the fuse, so the refusal is the hook's.
    function _tryExecuteMargin() private returns (bool ok_, bytes memory returnData_) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: DEPLOYED_MARGIN_FUSE,
            data: abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData({usd6: 1e6, toPerp: true})))
        });
        vm.prank(alpha);
        (ok_, returnData_) = vault.call(abi.encodeCall(IAccountModeDeployedVaultSurface.execute, (actions)));
    }
}
