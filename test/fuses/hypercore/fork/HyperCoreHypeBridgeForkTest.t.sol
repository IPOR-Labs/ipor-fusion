// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FusionFactory} from "../../../../contracts/factory/FusionFactory.sol";
import {FusionFactoryLogicLib} from "../../../../contracts/factory/lib/FusionFactoryLogicLib.sol";
import {PlasmaVault, FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {PriceOracleMiddlewareManager} from "../../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {IporFusionMarkets} from "../../../../contracts/libraries/IporFusionMarkets.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {ERC20BalanceFuse} from "../../../../contracts/fuses/erc20/Erc20BalanceFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreHypeBridgeFuse,
    HyperCoreHypeBridgeFuseEnterData,
    HyperCoreHypeBridgeFuseExitData
} from "../../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCoreHypeBridgeCreateFuse} from "../../../../contracts/fuses/hypercore/HyperCoreHypeBridgeCreateFuse.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {
    HyperlendSupplyFuse,
    HyperlendSupplyFuseEnterData
} from "../../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBalanceFuse} from "../../../../contracts/fuses/hyperlend/HyperlendBalanceFuse.sol";
import {HyperlendSubstrateLib} from "../../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {IHyperlendPoolDataProvider} from "../../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";

import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {NavJumpFloorFixture} from "../HyperCoreNavJumpFloorFixture.sol";
import {MutableValuePriceFeed} from "../../../managers/MutableValuePriceFeed.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {IHypeBridgeForkVault} from "./interfaces/IHypeBridgeForkVault.sol";
import {IHypeBridgeForkWhype} from "./interfaces/IHypeBridgeForkWhype.sol";
import {IHypeBridgeForkFuse} from "./interfaces/IHypeBridgeForkFuse.sol";
import {IHypeBridgeForkCapitalFlowHook} from "./interfaces/IHypeBridgeForkCapitalFlowHook.sol";
import {IHypeBridgeForkCoreWriter} from "./interfaces/IHypeBridgeForkCoreWriter.sol";

/// @title HyperCoreHypeBridgeForkTest
/// @notice IL-9781 fork test of the HYPE bridge on HyperEVM mainnet. Real on the fork: the WHYPE contract, the HYPE
///         system contract `0x2222...2222` (its `Received` log), the CoreWriter `0x3333...3333` (its `RawAction`
///         log), the Hyperlend pool and the deployed market-55 set (order, margin, send and balance fuses, both
///         pre-hooks) on a vault cloned from the deployed factory. Mocked: the HyperCore read precompiles (a fork does
///         not execute them) and the delivery itself: the system transfer from `0x2222...2222` is a value call from
///         that address with the gas budget a system transaction leaves the recipient.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite, so it may use
///      `vm.warp`. The delivery budgets are TOTAL budgets: a call with value adds a stipend of 2300 gas to the
///      forwarded gas, so a total of 2300 is `gas: 0` and a total of 9000 is `gas: 6700`. The vault functions are called
///      through `IHypeBridgeForkVault` (deployed vault ABI).
contract HyperCoreHypeBridgeForkTest is Test {
    /// @dev Raised by `_find` when no recorded log matches the emitter and the first topic
    error LogNotFound(address emitter, bytes32 topic0);

    uint256 private constant FORK_BLOCK = 53_511_000;
    uint256 private constant MARKET_ID = 55;

    address private constant FACTORY = 0x6bBc827F34b4e862d15215ABd4AC0E3886181665;

    // Deployed market-55 set (ipor-abi mainnet/mainnet-hyperevm-fusion/addresses.json).
    address private constant DEPLOYED_ORDER_FUSE = 0xC51a74b7c7299D90993B5162B0a64f5E3CEb132c;
    address private constant DEPLOYED_BALANCE_FUSE = 0xac4e98210027313E25f1a4655096FFAd0d47b7F7;
    address private constant DEPLOYED_MARGIN_FUSE = 0x374fc547610098a48E17686F43579b61A3512D66;
    address private constant DEPLOYED_SEND_FUSE = 0x01F14e0BD481269b3EaadA57e698fD904d45079b;
    address private constant DEPLOYED_CAPITAL_FLOW_PRE_HOOK = 0x3ef32a6005AadF9A696347e99c0Fc3C4Dafe344C;
    address private constant DEPLOYED_PENDING_ACTION_PRE_HOOK = 0xB4c7B646Ad0FF89D7fAF9Efc36550b062e72883e;

    address private constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address private constant WHYPE = 0x5555555555555555555555555555555555555555;
    address private constant HYPE_SYSTEM_ADDRESS = 0x2222222222222222222222222222222222222222;
    address private constant CORE_WRITER = 0x3333333333333333333333333333333333333333;

    /// @dev Slot of the adapter address in the vault storage (the ERC-7201 slot of the bridge storage library)
    bytes32 private constant ADAPTER_SLOT = 0x5f7e6436e07acdcd2dc8d34cc28c3ece6f14dff189bcb815fff03f55af8b0000;

    /// @dev `Received(address indexed user, uint256 amount)` of the HYPE system contract; the value measured by the
    ///      mainnet probe (`topics[1]` is the sender, `data` is the amount in wei)
    bytes32 private constant RECEIVED_TOPIC = 0x88a5966d370b9919b20f3e2c13ff65706f196a4e32cc2c12bf57088f88525874;
    /// @dev `RawAction(address indexed user, bytes data)` of the CoreWriter (`topics[1]` is the sender, `data` is the
    ///      ABI-encoded action bytes)
    bytes32 private constant RAW_ACTION_TOPIC = keccak256("RawAction(address,bytes)");

    /// @dev `HyperCoreActionSettled(uint256)` of the vault (the pending-action hook latches a settled record)
    bytes32 private constant SETTLED_TOPIC = keccak256("HyperCoreActionSettled(uint256)");
    /// @dev ERC-7201 slot of the pending record in the vault storage (`HyperCorePendingLib`)
    bytes32 private constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;

    uint64 private constant HYPE_TOKEN = 150;
    uint256 private constant DAO_FEE_PACKAGE = 0;
    /// @dev Budget of the creation `execute`, which is sent in a HyperEVM big block because the adapter's creation code
    ///      no longer fits the small block. Measured with this build: about 2.90 million gas (the logged value). The
    ///      hypercore README puts the optimizer profile with runs 1,000,000 at about 0.5 million more, so 4 million
    ///      covers every profile with a margin.
    uint256 private constant BIG_BLOCK_CREATION_BUDGET = 4_000_000;
    uint256 private constant RESCUE_DELAY = 7 days;
    uint256 private constant STIPEND = 2300;
    uint256 private constant BUDGET_MIN = 2300;
    uint256 private constant BUDGET_MAX = 9000;

    /// @dev 0.5 HYPE in HyperCore units and in wei
    uint64 private constant AMOUNT_CORE = 50_000_000;
    uint256 private constant AMOUNT_EVM = 500_000_000_000_000_000;

    HyperCoreMockState private core;
    address private vault;
    address private accessManager;
    address private priceManager;

    HyperCoreHypeBridgeFuse private bridgeFuse;
    HyperCoreHypeBridgeCreateFuse private createFuse;
    HyperlendSupplyFuse private supplyFuse;
    HyperlendBalanceFuse private hyperlendBalanceFuse;
    ERC20BalanceFuse private erc20BalanceFuse;
    MutableValuePriceFeed private hypeFeed;
    MutableValuePriceFeed private usdcFeed;

    address private owner = makeAddr("owner");
    address private atomist = makeAddr("atomist");
    address private alpha = makeAddr("alpha");
    address private fuseManager = makeAddr("fuseManager");
    address private user = makeAddr("user");

    /// @dev The part of the vault's pending record the bridge tests look at
    struct PendingRecord {
        uint8 actionClass;
        uint8 effectKind;
        uint64 effectTokenIndex;
        address effectEvmAsset;
        uint64 pendingUntil;
        uint64 timeoutAt;
        uint256 expectedBalance;
    }

    /// @dev Everything the deployed market-55 scenario observes, compared as one value
    struct DeployedSetTrace {
        bytes marginPayload;
        bool depositInWindowOk;
        bytes depositInWindowRevert;
        bool executeInWindowOk;
        bytes executeInWindowRevert;
        uint256 sharesAfterWindow;
        uint256 marketValue;
        uint256 totalAssets;
        uint256 rawActions;
    }

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(1_000);

        _cloneVault();
        _grantRoles();
        _configurePrices();
        _installDeployedHooks();
        _configureMarkets();

        deal(USDC, user, 1_000_000e6, true);
        vm.prank(user);
        IERC20(USDC).approve(vault, type(uint256).max);
        // First shareholder before Core holds any value.
        vm.prank(user);
        IHypeBridgeForkVault(vault).deposit(1_000e6, user);
    }

    // ---------------------------------------------------------------------
    // 1. Conditions: the real system contracts
    // ---------------------------------------------------------------------

    /// @notice The code and the log shapes the other tests rely on exist on the pinned block: a plain value transfer
    ///         to the HYPE system contract logs `Received(sender, amount)`, and the CoreWriter logs
    ///         `RawAction(sender, data)` with the action bytes
    function testRealSystemContractsEmitTheLogsTheBridgeRelaysOn() public {
        assertEq(block.chainid, 999, "HyperEVM mainnet");
        assertEq(block.number, FORK_BLOCK, "pinned block");
        assertGt(WHYPE.code.length, 0, "WHYPE has code");
        assertGt(HYPE_SYSTEM_ADDRESS.code.length, 0, "HYPE system contract has code");
        assertGt(CORE_WRITER.code.length, 0, "CoreWriter has code");
        assertEq(keccak256("Received(address,uint256)"), RECEIVED_TOPIC, "Received topic is the probed one");

        vm.deal(address(this), 1 ether);
        vm.recordLogs();
        (bool sent, ) = HYPE_SYSTEM_ADDRESS.call{value: 12_345e10}("");
        assertTrue(sent, "value transfer to the HYPE system contract");
        Vm.Log[] memory received = vm.getRecordedLogs();
        assertEq(_count(received, HYPE_SYSTEM_ADDRESS, RECEIVED_TOPIC), 1, "one Received log");
        Vm.Log memory log = _find(received, HYPE_SYSTEM_ADDRESS, RECEIVED_TOPIC);
        assertEq(log.topics.length, 2, "Received has one topic after the signature");
        assertEq(log.topics[1], bytes32(uint256(uint160(address(this)))), "Received names the sender");
        assertEq(log.data, abi.encode(uint256(12_345e10)), "Received carries the amount in wei");

        bytes memory action = HyperCoreLib.encodeSpotSend(address(0xBEEF), HYPE_TOKEN, 7);
        vm.recordLogs();
        IHypeBridgeForkCoreWriter(CORE_WRITER).sendRawAction(action);
        Vm.Log[] memory written = vm.getRecordedLogs();
        assertEq(_count(written, CORE_WRITER, RAW_ACTION_TOPIC), 1, "one RawAction log");
        log = _find(written, CORE_WRITER, RAW_ACTION_TOPIC);
        assertEq(log.topics[1], bytes32(uint256(uint160(address(this)))), "RawAction names the sender");
        assertEq(abi.decode(log.data, (bytes)), action, "RawAction carries the action bytes");
    }

    /// @notice The vault is a clone of the deployed template and the market-55 set is the deployed one
    function testDeployedSetAndClonedVaultIdentity() public view {
        address[4] memory fuses = [
            DEPLOYED_ORDER_FUSE,
            DEPLOYED_BALANCE_FUSE,
            DEPLOYED_MARGIN_FUSE,
            DEPLOYED_SEND_FUSE
        ];
        for (uint256 i; i < fuses.length; ++i) {
            assertGt(fuses[i].code.length, 0, "fuse has code");
            assertEq(IHypeBridgeForkFuse(fuses[i]).MARKET_ID(), MARKET_ID, "fuse market id");
            assertEq(IHypeBridgeForkFuse(fuses[i]).VERSION(), fuses[i], "fuse VERSION is its own address");
        }
        assertEq(
            IHypeBridgeForkCapitalFlowHook(DEPLOYED_CAPITAL_FLOW_PRE_HOOK).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "capital-flow hook marker"
        );
        assertGt(DEPLOYED_PENDING_ACTION_PRE_HOOK.code.length, 0, "pending-action hook has code");

        address template = FusionFactory(FACTORY).getBaseAddresses().plasmaVaultCoreBase;
        assertEq(
            vault.code,
            abi.encodePacked(hex"363d3d373d3d3d363d73", template, hex"5af43d82803e903d91602b57fd5bf3"),
            "vault is a minimal proxy of the deployed template"
        );
    }

    // ---------------------------------------------------------------------
    // 2. Creation of the adapter and its gas
    // ---------------------------------------------------------------------

    /// @notice `enter()` of the creation fuse through `execute` creates the adapter bound to the vault, stores it in
    ///         the slot the bridge fuse reads and stays inside the gas budget of a HyperEVM big block
    function testCreationExecuteCreatesTheAdapterAndFitsTheBigBlockBudget() public {
        _addBridgeFuses();
        assertEq(_storedAdapter(), address(0), "no adapter before the creation");

        vm.recordLogs();
        uint64 gasUsed = _createAdapter();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        emit log_named_uint("createFuse.enter() execute gas (first creation)", gasUsed);

        address adapter = _storedAdapter();
        assertTrue(adapter != address(0), "adapter stored");
        assertGt(adapter.code.length, 0, "adapter has code");
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).VAULT(), vault, "adapter is bound to the vault");
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).WHYPE(), WHYPE, "adapter WHYPE");
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).HYPE_TOKEN_INDEX(), HYPE_TOKEN, "adapter token index");
        assertEq(
            adapter,
            vm.computeCreateAddress(vault, vm.getNonce(vault) - 1),
            "adapter was created by the vault (its first nonce is consumed)"
        );

        // The one creation event, emitted by the vault, with the exact data.
        bytes32 createdTopic = keccak256("HyperCoreHypeBridgeCreateFuseAdapterCreated(address,address,address,uint64)");
        assertEq(_count(logs, vault, createdTopic), 1, "one creation event");
        assertEq(
            _find(logs, vault, createdTopic).data,
            abi.encode(address(createFuse), adapter, WHYPE, HYPE_TOKEN),
            "creation event data"
        );

        assertLt(gasUsed, BIG_BLOCK_CREATION_BUDGET, "the creation execute stays inside the big block budget");
    }

    // ---------------------------------------------------------------------
    // 3. enter: real WHYPE unwrap, real system contract, real CoreWriter
    // ---------------------------------------------------------------------

    /// @notice `enter` unwraps real WHYPE in the adapter and sends the native HYPE to `0x2222...2222`, which logs
    ///         `Received(adapter, aEvm)`; once the credit is visible, `finalize()` forwards it to the vault with a
    ///         CoreWriter `RawAction` of exactly `spotSend(vault, 150, a)`
    function testEnterUnwrapsRealWhypeAndFinalizeForwardsToTheVault() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        core.setCoreUserExists(adapter, true);
        _wrapToVault(1 ether);
        uint256 whypeSupplyBefore = IERC20(WHYPE).totalSupply();
        uint256 whypeContractNativeBefore = WHYPE.balance;

        vm.recordLogs();
        _execute(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.enter, (HyperCoreHypeBridgeFuseEnterData({amount: AMOUNT_EVM})))
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Real unwrap: the WHYPE left the vault, the adapter holds nothing, the WHYPE contract paid the native HYPE.
        assertEq(IERC20(WHYPE).balanceOf(vault), 1 ether - AMOUNT_EVM, "vault WHYPE reduced by aEvm");
        assertEq(IERC20(WHYPE).balanceOf(adapter), 0, "adapter WHYPE unwrapped");
        assertEq(adapter.balance, 0, "adapter forwarded all native HYPE");
        assertEq(IERC20(WHYPE).totalSupply(), whypeSupplyBefore - AMOUNT_EVM, "WHYPE burned");
        assertEq(WHYPE.balance, whypeContractNativeBefore - AMOUNT_EVM, "WHYPE contract paid the native HYPE");

        // Real system contract: exactly one Received(adapter, aEvm); no CoreWriter action in this direction.
        assertEq(_count(logs, HYPE_SYSTEM_ADDRESS, RECEIVED_TOPIC), 1, "one Received log");
        Vm.Log memory received = _find(logs, HYPE_SYSTEM_ADDRESS, RECEIVED_TOPIC);
        assertEq(received.topics.length, 2, "Received topics");
        assertEq(received.topics[1], bytes32(uint256(uint160(adapter))), "Received names the adapter");
        assertEq(received.data, abi.encode(AMOUNT_EVM), "Received carries aEvm");
        assertEq(_countTopic(logs, RAW_ACTION_TOPIC), 0, "no CoreWriter action in enter");

        // The credit is not visible yet: nothing to forward.
        assertEq(uint8(IHyperCoreHypeBridgeAdapter(adapter).nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));

        // HyperCore credits the adapter's account; the operator forwards it to the vault.
        _setSpot(adapter, AMOUNT_CORE);
        vm.recordLogs();
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter.Step step = IHyperCoreHypeBridgeAdapter(adapter).finalize();
        logs = vm.getRecordedLogs();

        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.ForwardToVault), "forward step");
        assertEq(_countTopic(logs, RAW_ACTION_TOPIC), 1, "one CoreWriter action");
        Vm.Log memory raw = _find(logs, CORE_WRITER, RAW_ACTION_TOPIC);
        assertEq(raw.topics[1], bytes32(uint256(uint160(adapter))), "the action is the adapter's");
        assertEq(
            abi.decode(raw.data, (bytes)),
            HyperCoreLib.encodeSpotSend(vault, HYPE_TOKEN, AMOUNT_CORE),
            "spotSend(vault, 150, a) bytes"
        );
    }

    // ---------------------------------------------------------------------
    // 4. exit and the delivery under the total gas budgets
    // ---------------------------------------------------------------------

    /// @notice Whole exit with the smallest budget a system transaction leaves the recipient (2300 gas in total)
    function testExitDeliveryUnderTotalBudget2300() public {
        _runExitWithDelivery(BUDGET_MIN);
    }

    /// @notice Whole exit with the full budget of a system transaction (9000 gas in total)
    function testExitDeliveryUnderTotalBudget9000() public {
        _runExitWithDelivery(BUDGET_MAX);
    }

    /// @notice The same delivery to the vault address reverts at both budgets and moves nothing
    function testDeliveryToTheVaultRevertsUnderBothBudgets() public {
        _addBridgeFuses();
        uint256 vaultNativeBefore = vault.balance;
        uint256 budgetLoop = BUDGET_MIN;
        for (uint256 i; i < 2; ++i) {
            vm.deal(HYPE_SYSTEM_ADDRESS, 0);
            (bool ok, bytes memory data) = _deliver(vault, AMOUNT_EVM, budgetLoop);
            assertFalse(ok, "delivery to the vault is refused");
            assertEq(data.length, 0, "refusal carries no data (the vault has no payable entry)");
            assertEq(vault.balance, vaultNativeBefore, "vault native balance did not move");
            assertEq(HYPE_SYSTEM_ADDRESS.balance, AMOUNT_EVM, "the value stayed with the sender");
            budgetLoop = BUDGET_MAX;
        }

        // The adapter accepts the very same delivery.
        _createAdapter();
        address adapter = _storedAdapter();
        (bool accepted, ) = _deliver(adapter, AMOUNT_EVM, BUDGET_MIN);
        assertTrue(accepted, "the adapter accepts what the vault refuses");
        assertEq(adapter.balance, AMOUNT_EVM, "adapter received the value");
    }

    // ---------------------------------------------------------------------
    // 5. The delivered WHYPE goes to Hyperlend in the next execute
    // ---------------------------------------------------------------------

    /// @notice After the bridge window closes, the next `execute` supplies the delivered WHYPE to the real Hyperlend
    ///         pool; before it closes the deployed pending-action hook refuses that `execute` with exact data
    function testDeliveredWhypeIsSuppliedToHyperlendInTheNextExecute() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        _setSpot(vault, AMOUNT_CORE);
        core.setCoreUserExists(adapter, true);

        uint256 exitAt = block.timestamp;
        _execute(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.exit, (HyperCoreHypeBridgeFuseExitData({amountWei: AMOUNT_CORE})))
        );
        _assertRecordBoundToAdapter(adapter, AMOUNT_EVM);
        // HyperCore moves the HYPE: the vault is debited when the adapter is credited.
        _setSpot(vault, 0);
        _setSpot(adapter, AMOUNT_CORE);
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        _setSpot(adapter, 0);
        (bool delivered, ) = _deliver(adapter, AMOUNT_EVM, BUDGET_MAX);
        assertTrue(delivered, "delivery to the adapter");
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        assertEq(IERC20(WHYPE).balanceOf(vault), AMOUNT_EVM, "vault holds the delivered WHYPE");

        // Inside the window the deployed hook refuses every ordinary execute.
        (bool ok, bytes memory revertData) = _tryExecute(_supplyAction(AMOUNT_EVM));
        assertFalse(ok, "supply refused while the bridge record is open");
        assertEq(
            revertData,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, uint64(exitAt + 2)),
            "refusal data of the open window"
        );
        assertEq(IERC20(WHYPE).balanceOf(vault), AMOUNT_EVM, "nothing moved by the refused execute");

        // After the window and a later Core block the same execute supplies the WHYPE.
        vm.warp(exitAt + 3);
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
        uint256 aTokenBefore = _aTokenBalance();
        _execute(address(supplyFuse), _supplyData(AMOUNT_EVM));

        assertEq(IERC20(WHYPE).balanceOf(vault), 0, "the delivered WHYPE left the vault");
        assertApproxEqAbs(_aTokenBalance() - aTokenBefore, AMOUNT_EVM, 2, "the same amount sits in Hyperlend");
        assertGt(
            IHypeBridgeForkVault(vault).totalAssetsInMarket(IporFusionMarkets.HYPERLEND),
            0,
            "market 63 holds value"
        );
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = MARKET_ID;
        vm.prank(atomist);
        IHypeBridgeForkVault(vault).updateMarketsBalances(marketIds);
        assertEq(
            IHypeBridgeForkVault(vault).totalAssetsInMarket(MARKET_ID),
            0,
            "market 55 holds no residual HYPE value"
        );
    }

    // ---------------------------------------------------------------------
    // 6. The deployed market-55 set does not change when the new fuses are added
    // ---------------------------------------------------------------------

    /// @notice The same scenario on the deployed market-55 set gives the same payload, refusals, shares and values
    ///         before and after the two new fuses are added, granted and the adapter is created
    function testDeployedSetBehavesTheSameBeforeAndAfterAddingTheBridgeFuses() public {
        uint256 id = vm.snapshotState();
        DeployedSetTrace memory before_ = _runDeployedSetScenario();
        _assertDeployedSetTrace(before_);
        vm.revertToState(id);

        _addBridgeFuses();
        _createAdapter();
        assertTrue(_storedAdapter() != address(0), "the new fuses are in place");
        DeployedSetTrace memory after_ = _runDeployedSetScenario();
        _assertDeployedSetTrace(after_);

        assertEq(abi.encode(after_), abi.encode(before_), "the deployed set reacts to the new fuses");
    }

    // ---------------------------------------------------------------------
    // 7. The deployed hooks settle the bridge record through the adapter's view
    // ---------------------------------------------------------------------

    /// @notice An `exit` record names the adapter as its effect asset. Before the adapter pays, neither the elapsed
    ///         window nor a large WHYPE donation to the vault (real WHYPE) lets the deployed hooks close it. Once the
    ///         adapter has paid the vault, the deployed pending-action hook settles it and the next `execute` passes
    function testExitRecordIsSettledByDeployedHooksThroughTheAdapterViewAndNotByADonation() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        _setSpot(vault, AMOUNT_CORE);
        core.setCoreUserExists(adapter, true);

        _execute(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.exit, (HyperCoreHypeBridgeFuseExitData({amountWei: AMOUNT_CORE})))
        );
        PendingRecord memory record = _assertRecordBoundToAdapter(adapter, AMOUNT_EVM);
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), 0, "nothing delivered yet");

        _setSpot(vault, 0);
        _setSpot(adapter, AMOUNT_CORE);
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        _setSpot(adapter, 0);

        // A WHYPE inflow of more than aEvm to the vault, the old threshold of this record, and the system delivery to
        // the adapter that is not paid on yet.
        _wrapToVault(3 * AMOUNT_EVM);
        (bool delivered, ) = _deliver(adapter, AMOUNT_EVM, BUDGET_MAX);
        assertTrue(delivered, "delivery to the adapter");

        vm.warp(record.pendingUntil + 1);
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
        assertLt(block.timestamp, record.timeoutAt, "the timeout has not passed: only the effect can settle it");
        bytes memory refusal = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            record.pendingUntil
        );
        (bool ok, bytes memory revertData) = _tryExecute(_supplyAction(AMOUNT_EVM));
        assertFalse(ok, "the donation does not settle the record");
        assertEq(revertData, refusal, "refusal data of the open record");
        (ok, revertData) = _tryDeposit(100e6);
        assertFalse(ok, "a deposit is refused as well");
        assertEq(revertData, refusal, "deposit refusal data");
        assertEq(_readRecord().actionClass, record.actionClass, "the record is still open");

        // The adapter pays the vault: the view counts the delivery and the deployed hook closes the record.
        vm.recordLogs();
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter.Step step = IHyperCoreHypeBridgeAdapter(adapter).finalize();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap-and-pay step");
        vm.getRecordedLogs();
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), AMOUNT_EVM, "the view counts the delivery");
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(user), 0, "the view counts only the vault");

        vm.recordLogs();
        (ok, revertData) = _tryExecute(_supplyAction(AMOUNT_EVM));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, "the next execute passes once the adapter has paid");
        assertEq(_count(logs, vault, SETTLED_TOPIC), 1, "the hook latched the record");
        assertEq(_find(logs, vault, SETTLED_TOPIC).data, abi.encode(uint256(1)), "the first nonce settled");
        assertEq(_readRecord().actionClass, 0, "the record is cleared");
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), AMOUNT_EVM, "the counter stays");
    }

    /// @notice An `enter` record names the adapter as its effect asset too. A HyperCore credit on the vault's own HYPE
    ///         account and a WHYPE donation do not settle it; the visible debit of the adapter's forward to the vault
    ///         does, through the view of the adapter and the deployed hooks
    function testEnterRecordIsSettledByDeployedHooksWhenTheForwardDebitIsVisible() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        core.setCoreUserExists(adapter, true);
        _wrapToVault(1 ether);

        _execute(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.enter, (HyperCoreHypeBridgeFuseEnterData({amount: AMOUNT_EVM})))
        );
        PendingRecord memory record = _assertRecordBoundToAdapter(adapter, AMOUNT_EVM);

        // HyperCore credits the adapter and the operator forwards the HYPE to the vault's account.
        _setSpot(adapter, AMOUNT_CORE);
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), 0, "the debit is not visible yet");

        // The old effect, a HYPE credit on the vault's account (it stays: it is the forwarded HYPE), and a WHYPE
        // donation: neither settles the record.
        _setSpot(vault, AMOUNT_CORE);
        _wrapToVault(3 * AMOUNT_EVM);
        vm.warp(record.pendingUntil + 1);
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
        assertLt(block.timestamp, record.timeoutAt, "the timeout has not passed: only the effect can settle it");
        bytes memory refusal = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            record.pendingUntil
        );
        (bool ok, bytes memory revertData) = _tryExecute(_supplyAction(AMOUNT_EVM));
        assertFalse(ok, "neither the credit nor the donation settles the record");
        assertEq(revertData, refusal, "refusal data of the open record");
        (ok, revertData) = _tryDeposit(100e6);
        assertFalse(ok, "a deposit is refused as well");
        assertEq(revertData, refusal, "deposit refusal data");

        // The debit of the forward becomes visible (the vault's credit is already there): the view counts it before
        // the completion is written.
        _setSpot(adapter, 0);
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), AMOUNT_EVM, "the view shows the delivery");
        vm.recordLogs();
        (ok, revertData) = _tryDeposit(100e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, "the deployed capital-flow hook settles the record and the deposit passes");
        assertEq(_count(logs, vault, SETTLED_TOPIC), 1, "the hook latched the record");
        assertEq(_readRecord().actionClass, 0, "the record is cleared");

        // Writing the completion keeps the same value in the counter.
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        assertEq(IHyperCoreHypeBridgeAdapter(adapter).balanceOf(vault), AMOUNT_EVM, "the counter holds the delivery");
        assertTrue(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "the adapter is idle again");
    }

    // ---------------------------------------------------------------------
    // 8. Rescue by the owner of a real factory vault
    // ---------------------------------------------------------------------

    /// @notice The owner of the cloned vault requests the rescue, waits the delay and gets the adapter's native HYPE
    ///         (wrapped in the real WHYPE), its WHYPE and a real ERC-20 to the vault; the roles are read from the
    ///         vault's own access manager, so the operator and the atomist cannot do it
    function testOwnerRescuesToTheVaultWithRealWhypeAfterTheDelay() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        vm.deal(adapter, 0.3 ether);
        _wrapTo(adapter, 0.2 ether);
        deal(USDC, adapter, 5e6, true);

        bytes memory notOwner;
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector)
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);

        address[3] memory notOwners = [alpha, atomist, user];
        for (uint256 i; i < notOwners.length; ++i) {
            notOwner = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector,
                notOwners[i]
            );
            vm.prank(notOwners[i]);
            vm.expectRevert(notOwner);
            IHyperCoreHypeBridgeAdapter(adapter).requestRescue();
        }

        uint64 executableAt = uint64(block.timestamp + RESCUE_DELAY);
        vm.recordLogs();
        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).requestRescue();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 requestedTopic = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequested.selector;
        assertEq(_find(logs, adapter, requestedTopic).data, abi.encode(owner, executableAt), "request event");
        IHyperCoreHypeBridgeAdapter.RescueState memory state = IHyperCoreHypeBridgeAdapter(adapter).getRescueState();
        assertEq(state.requestedBy, owner, "requester");
        assertEq(state.executableAt, executableAt, "deadline is the request plus seven days");
        assertFalse(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "an open request closes the bridge");

        // Too early, one second before the deadline, and by a caller that is not an owner after it.
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueTooEarly.selector,
                uint256(executableAt)
            )
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);
        vm.warp(executableAt - 1);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueTooEarly.selector,
                uint256(executableAt)
            )
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);
        vm.warp(executableAt);
        vm.prank(alpha);
        vm.expectRevert(
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector, alpha)
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);

        uint256 vaultWhypeBefore = IERC20(WHYPE).balanceOf(vault);
        uint256 whypeSupplyBefore = IERC20(WHYPE).totalSupply();
        uint256 whypeNativeBefore = WHYPE.balance;
        uint256 ownerWhypeBefore = IERC20(WHYPE).balanceOf(owner);
        vm.recordLogs();
        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);
        logs = vm.getRecordedLogs();

        bytes32 rescuedTopic = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescuedToVault.selector;
        assertEq(_count(logs, adapter, rescuedTopic), 1, "one rescue event");
        assertEq(_find(logs, adapter, rescuedTopic).data, abi.encode(WHYPE, 0.3 ether, 0.5 ether), "rescue event data");
        assertEq(IERC20(WHYPE).balanceOf(vault), vaultWhypeBefore + 0.5 ether, "the vault got native plus WHYPE");
        assertEq(IERC20(WHYPE).balanceOf(owner), ownerWhypeBefore, "the owner got nothing");
        assertEq(adapter.balance, 0, "no native HYPE left on the adapter");
        assertEq(IERC20(WHYPE).balanceOf(adapter), 0, "no WHYPE left on the adapter");
        assertEq(IERC20(WHYPE).totalSupply(), whypeSupplyBefore + 0.3 ether, "the real WHYPE minted the wrapped part");
        assertEq(WHYPE.balance, whypeNativeBefore + 0.3 ether, "the real WHYPE took the native HYPE");

        uint256 vaultUsdcBefore = IERC20(USDC).balanceOf(vault);
        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(USDC);
        assertEq(IERC20(USDC).balanceOf(vault), vaultUsdcBefore + 5e6, "a real ERC-20 goes to the vault too");
        assertEq(IERC20(USDC).balanceOf(adapter), 0, "no USDC left on the adapter");

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector)
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueToVault(WHYPE);
    }

    /// @notice The Core rescue sends one raw action to the real CoreWriter with exactly `spotSend(vault, index, x)`
    ///         while the `0x801` read reverts (it is not read at all); the first one retires the adapter, the second
    ///         does not retire it again
    function testCoreRescueSendsTheExactRawActionWhileSpotBalanceReadReverts() public {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();

        core.setFail(address(0x801), true);
        vm.prank(alpha);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, address(0x801)));
        IHyperCoreHypeBridgeAdapter(adapter).sweepCoreToVault(AMOUNT_CORE);

        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).requestRescue();
        vm.warp(block.timestamp + RESCUE_DELAY);

        vm.expectCall(address(0x801), bytes(""), 0);
        vm.recordLogs();
        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueCoreToVault(HYPE_TOKEN, AMOUNT_CORE);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        Vm.Log[] memory own = _byEmitters(logs, adapter, CORE_WRITER);
        assertEq(own.length, 3, "the retirement, the submission and the raw action");
        assertEq(own[0].emitter, adapter, "first the retirement");
        assertEq(own[0].topics[0], IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRetired.selector, "Retired");
        assertEq(own[1].emitter, adapter, "then the submission");
        assertEq(
            own[1].topics[0],
            IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCoreRescueSubmitted.selector,
            "CoreRescueSubmitted"
        );
        assertEq(own[1].data, abi.encode(HYPE_TOKEN, AMOUNT_CORE), "submission data");
        assertEq(own[2].emitter, CORE_WRITER, "then the real CoreWriter logs the action");
        assertEq(own[2].topics[0], RAW_ACTION_TOPIC, "RawAction");
        assertEq(own[2].topics[1], bytes32(uint256(uint160(adapter))), "the action is the adapter's");
        assertEq(
            abi.decode(own[2].data, (bytes)),
            HyperCoreLib.encodeSpotSend(vault, HYPE_TOKEN, AMOUNT_CORE),
            "spotSend(vault, 150, x) bytes"
        );

        // Another token: only the submission and the action, the adapter is retired once.
        vm.recordLogs();
        vm.prank(owner);
        IHyperCoreHypeBridgeAdapter(adapter).rescueCoreToVault(HyperCoreLib.USDC_TOKEN, 7);
        own = _byEmitters(vm.getRecordedLogs(), adapter, CORE_WRITER);
        assertEq(own.length, 2, "no second retirement");
        assertEq(
            abi.decode(own[1].data, (bytes)),
            HyperCoreLib.encodeSpotSend(vault, HyperCoreLib.USDC_TOKEN, 7),
            "spotSend(vault, 0, 7) bytes"
        );

        assertTrue(IHyperCoreHypeBridgeAdapter(adapter).getRescueState().retired, "retired for good");
        assertFalse(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "a retired adapter is never idle");
        vm.prank(alpha);
        vm.expectRevert(
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterIsRetired.selector)
        );
        IHyperCoreHypeBridgeAdapter(adapter).sweepToVault();
        vm.prank(alpha);
        vm.expectRevert(
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector, alpha)
        );
        IHyperCoreHypeBridgeAdapter(adapter).rescueCoreToVault(HYPE_TOKEN, 1);
    }

    // ---------------------------------------------------------------------
    // Flows
    // ---------------------------------------------------------------------

    function _runExitWithDelivery(uint256 totalBudget_) private {
        _addBridgeFuses();
        _createAdapter();
        address adapter = _storedAdapter();
        _setSpot(vault, AMOUNT_CORE);
        core.setCoreUserExists(adapter, true);
        uint256 vaultWhypeBefore = IERC20(WHYPE).balanceOf(vault);
        uint256 whypeSupplyBefore = IERC20(WHYPE).totalSupply();
        uint256 whypeContractNativeBefore = WHYPE.balance;

        // exit: the vault's own action sends the HYPE to the adapter's HyperCore account.
        vm.recordLogs();
        _execute(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.exit, (HyperCoreHypeBridgeFuseExitData({amountWei: AMOUNT_CORE})))
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countTopic(logs, RAW_ACTION_TOPIC), 1, "exit sends one CoreWriter action");
        Vm.Log memory raw = _find(logs, CORE_WRITER, RAW_ACTION_TOPIC);
        assertEq(raw.topics[1], bytes32(uint256(uint160(vault))), "the first action is the vault's");
        assertEq(
            abi.decode(raw.data, (bytes)),
            HyperCoreLib.encodeSpotSend(adapter, HYPE_TOKEN, AMOUNT_CORE),
            "spotSend(adapter, 150, a) bytes"
        );

        // HyperCore credits the adapter; the operator sends the HYPE on to the system address.
        _setSpot(vault, 0);
        _setSpot(adapter, AMOUNT_CORE);
        vm.recordLogs();
        vm.prank(alpha);
        IHyperCoreHypeBridgeAdapter.Step step = IHyperCoreHypeBridgeAdapter(adapter).finalize();
        logs = vm.getRecordedLogs();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut), "bridge-out step");
        assertEq(_countTopic(logs, RAW_ACTION_TOPIC), 1, "one CoreWriter action of the adapter");
        raw = _find(logs, CORE_WRITER, RAW_ACTION_TOPIC);
        assertEq(raw.topics[1], bytes32(uint256(uint160(adapter))), "the second action is the adapter's");
        assertEq(
            abi.decode(raw.data, (bytes)),
            HyperCoreLib.encodeSpotSend(HYPE_SYSTEM_ADDRESS, HYPE_TOKEN, AMOUNT_CORE),
            "spotSend(0x2222, 150, a) bytes"
        );

        // Not delivered yet: nothing to wrap.
        assertEq(uint8(IHyperCoreHypeBridgeAdapter(adapter).nextStep()), uint8(IHyperCoreHypeBridgeAdapter.Step.Wait));

        // The system transfer arrives with the total budget under test.
        _setSpot(adapter, 0);
        (bool ok, ) = _deliver(adapter, AMOUNT_EVM, totalBudget_);
        assertTrue(ok, "the adapter accepts the delivery");
        assertEq(adapter.balance, AMOUNT_EVM, "adapter holds the native HYPE");

        // finalize wraps in the real WHYPE and pays the vault.
        vm.recordLogs();
        vm.prank(alpha);
        step = IHyperCoreHypeBridgeAdapter(adapter).finalize();
        logs = vm.getRecordedLogs();
        assertEq(uint8(step), uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay), "wrap-and-pay step");
        assertEq(IERC20(WHYPE).balanceOf(vault), vaultWhypeBefore + AMOUNT_EVM, "vault has aEvm more WHYPE");
        assertEq(adapter.balance, 0, "adapter native balance wrapped");
        assertEq(IERC20(WHYPE).balanceOf(adapter), 0, "adapter pays everything on");
        assertEq(IERC20(WHYPE).totalSupply(), whypeSupplyBefore + AMOUNT_EVM, "WHYPE minted by the real contract");
        assertEq(WHYPE.balance, whypeContractNativeBefore + AMOUNT_EVM, "WHYPE contract holds the native HYPE");
        bytes32 paidTopic = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterPaidToVault.selector;
        assertEq(_count(logs, adapter, paidTopic), 1, "one paid event");
        assertEq(_find(logs, adapter, paidTopic).data, abi.encode(AMOUNT_EVM), "paid event carries aEvm");
        assertTrue(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "the adapter is idle again");
    }

    function _runDeployedSetScenario() private returns (DeployedSetTrace memory t) {
        core.setCoreUserExists(vault, true);
        _setSpot(vault, 0);
        core.setSpotBalance(
            vault,
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 500e8, hold: 0, entryNtl: 0})
        );
        core.setL1BlockNumber(5_000);
        uint64 orderBlock = core.getL1BlockNumber();

        vm.recordLogs();
        _execute(
            DEPLOYED_MARGIN_FUSE,
            abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData({usd6: 10e6, toPerp: true})))
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        t.rawActions = _countTopic(logs, RAW_ACTION_TOPIC);
        t.marginPayload = abi.decode(_find(logs, CORE_WRITER, RAW_ACTION_TOPIC).data, (bytes));
        uint256 sentAt = block.timestamp;

        // While the margin record is open the deployed hooks refuse a deposit and an ordinary execute.
        (t.depositInWindowOk, t.depositInWindowRevert) = _tryDeposit(100e6);
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: DEPLOYED_MARGIN_FUSE,
            data: abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData({usd6: 1e6, toPerp: true})))
        });
        vm.prank(alpha);
        (t.executeInWindowOk, t.executeInWindowRevert) = vault.call(
            abi.encodeCall(IHypeBridgeForkVault.execute, (actions))
        );
        assertEq(
            t.depositInWindowRevert,
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, uint64(sentAt + 2)),
            "deposit refusal data in the margin window"
        );

        // After the window and a later Core block the deployed hook closes the record and the deposit goes through.
        vm.warp(sentAt + 10);
        core.setL1BlockNumber(orderBlock + 1);
        uint256 sharesBefore = IHypeBridgeForkVault(vault).balanceOf(user);
        vm.prank(user);
        IHypeBridgeForkVault(vault).deposit(100e6, user);
        t.sharesAfterWindow = IHypeBridgeForkVault(vault).balanceOf(user) - sharesBefore;
        t.marketValue = IHypeBridgeForkVault(vault).totalAssetsInMarket(MARKET_ID);
        t.totalAssets = IERC20(USDC).balanceOf(vault);
    }

    /// @dev Concrete expectations, so that the "same before and after" comparison cannot pass on two empty traces
    function _assertDeployedSetTrace(DeployedSetTrace memory t_) private pure {
        assertEq(t_.rawActions, 1, "one CoreWriter action");
        assertEq(t_.marginPayload, HyperCoreLib.encodeUsdClassTransfer(10e6, true), "margin payload");
        assertFalse(t_.depositInWindowOk, "deposit refused in the margin window");
        assertFalse(t_.executeInWindowOk, "execute refused in the margin window");
        assertEq(t_.executeInWindowRevert, t_.depositInWindowRevert, "both refusals carry the same data");
        assertGt(t_.sharesAfterWindow, 0, "deposit after the window minted shares");
        assertEq(t_.marketValue, 500e6, "deployed balance fuse values the Core USDC");
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    function _cloneVault() private {
        FusionFactoryLogicLib.FusionInstance memory instance = FusionFactory(FACTORY).clone(
            "IL-9781 fork",
            "IL9781",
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

    /// @dev Prices of USDC (1) and WHYPE (41) in the clone's own price manager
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
        IHypeBridgeForkVault(vault).setPreHookImplementations(selectors, implementations, substrates);
    }

    /// @dev The deployed set on market 55, Hyperlend on market 63 and the ERC20 market 7 that values the WHYPE the
    ///      vault holds. Neither new fuse is added here.
    function _configureMarkets() private {
        supplyFuse = new HyperlendSupplyFuse(IporFusionMarkets.HYPERLEND, C.POOL_ADDRESSES_PROVIDER, 0.98e18);
        hyperlendBalanceFuse = new HyperlendBalanceFuse(IporFusionMarkets.HYPERLEND, C.POOL_ADDRESSES_PROVIDER);
        erc20BalanceFuse = new ERC20BalanceFuse(IporFusionMarkets.ERC20_VAULT_BALANCE);

        address[] memory fuses = new address[](5);
        fuses[0] = DEPLOYED_ORDER_FUSE;
        fuses[1] = DEPLOYED_MARGIN_FUSE;
        fuses[2] = DEPLOYED_SEND_FUSE;
        fuses[3] = address(supplyFuse);
        fuses[4] = address(erc20BalanceFuse);

        vm.startPrank(fuseManager);
        IHypeBridgeForkVault(vault).addFuses(fuses);
        IHypeBridgeForkVault(vault).addBalanceFuse(MARKET_ID, DEPLOYED_BALANCE_FUSE);
        IHypeBridgeForkVault(vault).addBalanceFuse(IporFusionMarkets.HYPERLEND, address(hyperlendBalanceFuse));
        IHypeBridgeForkVault(vault).addBalanceFuse(IporFusionMarkets.ERC20_VAULT_BALANCE, address(erc20BalanceFuse));

        IHypeBridgeForkVault(vault).grantMarketSubstrates(MARKET_ID, _marketSubstrates(false));

        bytes32[] memory hyperlendSubstrates = new bytes32[](2);
        hyperlendSubstrates[0] = HyperlendSubstrateLib.encodeAsset(WHYPE);
        hyperlendSubstrates[1] = HyperlendSubstrateLib.encodeAsset(USDC);
        IHypeBridgeForkVault(vault).grantMarketSubstrates(IporFusionMarkets.HYPERLEND, hyperlendSubstrates);

        bytes32[] memory erc20Substrates = new bytes32[](1);
        erc20Substrates[0] = HyperlendSubstrateLib.encodeAsset(WHYPE);
        IHypeBridgeForkVault(vault).grantMarketSubstrates(IporFusionMarkets.ERC20_VAULT_BALANCE, erc20Substrates);

        uint256[] memory marketIds = new uint256[](2);
        marketIds[0] = IporFusionMarkets.HYPERLEND;
        marketIds[1] = MARKET_ID;
        uint256[][] memory deps = new uint256[][](2);
        deps[0] = new uint256[](1);
        deps[0][0] = IporFusionMarkets.ERC20_VAULT_BALANCE;
        deps[1] = new uint256[](1);
        deps[1][0] = IporFusionMarkets.ERC20_VAULT_BALANCE;
        IHypeBridgeForkVault(vault).updateDependencyBalanceGraphs(marketIds, deps);
        vm.stopPrank();

        _registerCoreMetadata();
    }

    function _registerCoreMetadata() private {
        // Token 150 (HYPE) comes from the mock defaults (mainnet fixtures); USDC needs the deposit wallet as its EVM
        // contract, like on mainnet.
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24,
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );
        core.setMarkPx(0, 1_000_000);
        core.setOraclePx(0, 1_000_000);
        core.setCoreUserExists(vault, true);
    }

    /// @dev Substrates of market 55: the deployed set's perp-only configuration plus the HYPE token (the oracle key of
    ///      the bridged asset); `withBridgeCap_` adds the HYPE `SendCap` the bridge fuse requires
    function _marketSubstrates(bool withBridgeCap_) private view returns (bytes32[] memory) {
        bytes32[] memory subs = new bytes32[](withBridgeCap_ ? 7 : 6);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, USDC);
        subs[1] = HyperCoreSubstrateLib.encodePerpMarket(0, 1_000_000e6, false);
        subs[2] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, 1_000_000e8);
        subs[3] = HyperCoreSubstrateLib.encodeDestination(vault);
        subs[4] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6, 100e6);
        subs[5] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, WHYPE);
        if (withBridgeCap_) {
            subs[6] = HyperCoreSubstrateLib.encodeSendCap(HYPE_TOKEN, 1_000e8);
        }
        return NavJumpFloorFixture.withFloor(subs);
    }

    /// @dev Adds both new fuses to the vault and grants the HYPE `SendCap`; the adapter is not created here
    function _addBridgeFuses() private {
        bridgeFuse = new HyperCoreHypeBridgeFuse(MARKET_ID, WHYPE, HYPE_TOKEN);
        createFuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, WHYPE, HYPE_TOKEN);
        address[] memory fuses = new address[](2);
        fuses[0] = address(bridgeFuse);
        fuses[1] = address(createFuse);
        vm.startPrank(fuseManager);
        IHypeBridgeForkVault(vault).addFuses(fuses);
        IHypeBridgeForkVault(vault).grantMarketSubstrates(MARKET_ID, _marketSubstrates(true));
        vm.stopPrank();
    }

    /// @dev `execute` of the parameterless `enter()` of the creation fuse; returns the gas of that call
    function _createAdapter() private returns (uint64 gasUsed_) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(createFuse),
            data: abi.encodeCall(HyperCoreHypeBridgeCreateFuse.enter, ())
        });
        vm.prank(alpha);
        IHypeBridgeForkVault(vault).execute(actions);
        gasUsed_ = vm.lastCallGas().gasTotalUsed;
    }

    // ---------------------------------------------------------------------
    // Call helpers
    // ---------------------------------------------------------------------

    function _storedAdapter() private view returns (address) {
        return address(uint160(uint256(vm.load(vault, ADAPTER_SLOT))));
    }

    /// @dev Real wrap on the fork: native HYPE to the real WHYPE contract, the WHYPE to the vault
    function _wrapToVault(uint256 amount_) private {
        _wrapTo(vault, amount_);
    }

    /// @dev Real wrap on the fork: native HYPE to the real WHYPE contract, the WHYPE to `recipient_`
    function _wrapTo(address recipient_, uint256 amount_) private {
        vm.deal(address(this), amount_);
        IHypeBridgeForkWhype(WHYPE).deposit{value: amount_}();
        IHypeBridgeForkWhype(WHYPE).transfer(recipient_, amount_);
    }

    /// @dev Reads the fields of `HyperCorePendingLib.PendingAction` the bridge tests assert, from the vault storage
    function _readRecord() private view returns (PendingRecord memory record_) {
        bytes32 slot0 = vm.load(vault, PENDING_SLOT);
        record_.pendingUntil = uint64(uint256(slot0));
        record_.actionClass = uint8(uint256(slot0) >> 192);
        uint256 slot6 = uint256(vm.load(vault, bytes32(uint256(PENDING_SLOT) + 6)));
        record_.effectKind = uint8(slot6);
        record_.effectTokenIndex = uint64(slot6 >> 8);
        record_.effectEvmAsset = address(uint160(slot6 >> 72));
        record_.timeoutAt = uint64(uint256(vm.load(vault, bytes32(uint256(PENDING_SLOT) + 7))));
        record_.expectedBalance = uint256(vm.load(vault, bytes32(uint256(PENDING_SLOT) + 8)));
    }

    /// @dev A bridge record, in both directions: a Transfer whose effect is the delivery counter of the vault's adapter
    function _assertRecordBoundToAdapter(
        address adapter_,
        uint256 expectedBalance_
    ) private view returns (PendingRecord memory record_) {
        record_ = _readRecord();
        assertEq(record_.actionClass, uint8(HyperCorePendingLib.ActionClass.Transfer), "a Transfer record");
        assertEq(record_.effectKind, HyperCorePendingLib.EFFECT_EVM_BALANCE, "the effect is an EVM balance");
        assertEq(record_.effectEvmAsset, adapter_, "the effect asset is the vault's adapter");
        assertEq(record_.effectTokenIndex, 0, "the effect asset is not a HyperCore token");
        assertEq(record_.expectedBalance, expectedBalance_, "threshold: the counter before plus aEvm");
        assertGt(record_.timeoutAt, record_.pendingUntil, "a timeout after the window");
    }

    function _setSpot(address account_, uint64 totalWei_) private {
        core.setSpotBalance(
            account_,
            HYPE_TOKEN,
            HyperCoreMockState.SpotBalance({total: totalWei_, hold: 0, entryNtl: 0})
        );
    }

    function _execute(address fuse_, bytes memory data_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: fuse_, data: data_});
        vm.prank(alpha);
        IHypeBridgeForkVault(vault).execute(actions);
    }

    function _tryExecute(FuseAction memory action_) private returns (bool ok_, bytes memory returnData_) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        vm.prank(alpha);
        (ok_, returnData_) = vault.call(abi.encodeCall(IHypeBridgeForkVault.execute, (actions)));
    }

    function _tryDeposit(uint256 assets_) private returns (bool ok_, bytes memory returnData_) {
        vm.prank(user);
        (ok_, returnData_) = vault.call(abi.encodeCall(IHypeBridgeForkVault.deposit, (assets_, user)));
    }

    function _supplyData(uint256 amount_) private view returns (bytes memory) {
        return
            abi.encodeCall(HyperlendSupplyFuse.enter, (HyperlendSupplyFuseEnterData({asset: WHYPE, amount: amount_})));
    }

    function _supplyAction(uint256 amount_) private view returns (FuseAction memory) {
        return FuseAction({fuse: address(supplyFuse), data: _supplyData(amount_)});
    }

    function _aTokenBalance() private view returns (uint256 balance_) {
        (balance_, , , , , , , , ) = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER).getUserReserveData(WHYPE, vault);
    }

    /// @dev A system transfer: a value call from `0x2222...2222`. `totalBudget_` is the gas the recipient gets in
    ///      total; a call with value adds a stipend of 2300 to the forwarded gas, so the forwarded part is the rest.
    function _deliver(
        address recipient_,
        uint256 value_,
        uint256 totalBudget_
    ) private returns (bool ok_, bytes memory returnData_) {
        vm.deal(HYPE_SYSTEM_ADDRESS, value_);
        vm.prank(HYPE_SYSTEM_ADDRESS);
        (ok_, returnData_) = recipient_.call{value: value_, gas: totalBudget_ - STIPEND}("");
    }

    // ---------------------------------------------------------------------
    // Log helpers
    // ---------------------------------------------------------------------

    function _count(Vm.Log[] memory logs_, address emitter_, bytes32 topic0_) private pure returns (uint256 n_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                ++n_;
            }
        }
    }

    function _countTopic(Vm.Log[] memory logs_, bytes32 topic0_) private pure returns (uint256 n_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                ++n_;
            }
        }
    }

    /// @dev The logs of the two emitters, in order
    function _byEmitters(
        Vm.Log[] memory logs_,
        address first_,
        address second_
    ) private pure returns (Vm.Log[] memory out_) {
        uint256 n;
        out_ = new Vm.Log[](logs_.length);
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == first_ || logs_[i].emitter == second_) {
                out_[n++] = logs_[i];
            }
        }
        assembly {
            mstore(out_, n)
        }
    }

    function _find(Vm.Log[] memory logs_, address emitter_, bytes32 topic0_) private pure returns (Vm.Log memory) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                return logs_[i];
            }
        }
        revert LogNotFound(emitter_, topic0_);
    }
}
