// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {
    AssetDistributionProtectionLib,
    MarketLimit
} from "../../../contracts/libraries/AssetDistributionProtectionLib.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {UniversalReader, ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {IHyperCorePendingSafeFuse} from "../../../contracts/interfaces/IHyperCorePendingSafeFuse.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";

import {
    HyperCoreHypeBridgeFuse,
    HyperCoreHypeBridgeFuseEnterData,
    HyperCoreHypeBridgeFuseExitData
} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCoreHypeBridgeCreateFuse} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeCreateFuse.sol";
import {HyperCoreHypeBridgeAdapter} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeAdapter.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreHypeLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHypeLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";

import {HyperCoreTestHelper, HyperCoreMockUsdc} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {MockWrappedHype} from "./mocks/MockWrappedHype.sol";

import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @dev Minimal `IPriceOracleMiddleware` test double whose quote currency matches the deployed middleware, so the
///      vault accepts it as a replacement
contract HypeBridgeFuseTestOracle is IPriceOracleMiddleware {
    mapping(address => uint256) public prices;
    mapping(address => uint256) public priceDecimals;

    function setAssetPriceWithDecimals(address asset_, uint256 price_, uint256 decimals_) external {
        prices[asset_] = price_;
        priceDecimals[asset_] = decimals_;
    }

    function getAssetPrice(address asset_) external view returns (uint256 assetPrice, uint256 decimals) {
        assetPrice = prices[asset_];
        decimals = priceDecimals[asset_];
    }

    function getAssetsPrices(
        address[] calldata assets_
    ) external view returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        assetPrices = new uint256[](assets_.length);
        decimalsList = new uint256[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            assetPrices[i] = prices[assets_[i]];
            decimalsList[i] = priceDecimals[assets_[i]];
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

/// @dev Calls the token and then reverts: used to show that call expectations also see calls of a reverted frame
contract HypeBridgeFuseTestCallThenRevert {
    error CalledThenReverted();

    function run(MockWrappedHype token_, address to_, uint256 amount_) external {
        token_.transfer(to_, amount_);
        revert CalledThenReverted();
    }
}

/// @title HyperCoreHypeBridgeFuseTest
/// @notice Unit tests of the HYPE bridge fuse through a real vault: the adapter is created by the creating fuse, every
///         call goes through `PlasmaVault.execute`, the mock precompiles play HyperCore and the mock CoreWriter
///         records the raw actions.
/// @dev Notation. `S` is the vault's HYPE balance on HyperCore, `a` the transfer amount in HyperCore units (8
///      decimals), `aEvm = a * 1e10` the same in wei and `A` the value of `a` in WAD. Every refusal is asserted by its
///      full revert data. "No movement" is proven with `vm.expectCall(..., 0)` on the calls that would move funds
///      (WHYPE transfer and withdrawal, the adapter's start functions, the CoreWriter): a mock counter read after a
///      revert would prove nothing because the revert rolls it back.
contract HyperCoreHypeBridgeFuseTest is Test {
    uint256 private constant MARKET_ID = 55;
    uint64 private constant HYPE_INDEX = 150;
    uint64 private constant MIN = 1_000_000;
    uint64 private constant CAP = 800_000_000;
    uint64 private constant S_TOTAL = 1_000_000_000;
    uint256 private constant HYPE_PRICE = 40e8;
    uint256 private constant HYPE_PRICE_MOVED = 41e8;
    uint256 private constant PRICE_DECIMALS = 8;
    address private constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;

    /// @dev keccak256(abi.encode(uint256(keccak256("io.ipor.hypercore.pending")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;

    /// @dev keccak256(abi.encode(uint256(keccak256("io.ipor.hypercore.HypeBridgeAdapter")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ADAPTER_SLOT = 0x5f7e6436e07acdcd2dc8d34cc28c3ece6f14dff189bcb815fff03f55af8b0000;

    struct Record {
        uint64 pendingUntil;
        uint64 enqueuedL1Block;
        uint8 actionClass;
        uint24 actionId;
        bytes32 payloadHash;
        uint256 cachedValueWad;
        uint8 effectKind;
        uint64 effectTokenIndex;
        address effectEvmAsset;
        uint64 timeoutAt;
        uint256 expectedBalance;
    }

    HyperCoreMockState private core;
    MockCoreWriter private writer;
    PlasmaVault private vault;
    HyperCoreMockUsdc private usdc;
    MockWrappedHype private whype;
    HypeBridgeFuseTestOracle private oracle;
    HyperCoreHypeBridgeFuse private bridgeFuse;
    HyperCoreHypeBridgeCreateFuse private createFuse;
    HyperCoreBalanceFuse private balanceFuse;

    address private stranger = makeAddr("stranger");
    bool private noMovementArmed;

    function setUp() public {
        vm.warp(1_000_000);
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        writer = HyperCoreTestHelper.etchCoreWriter(vm);
        core.setL1BlockNumber(100);
        whype = new MockWrappedHype();

        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager, usdc, ) = HyperCoreTestHelper.deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        IporFusionAccessManager accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();

        oracle = new HypeBridgeFuseTestOracle();
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(oracle));
        oracle.setAssetPriceWithDecimals(address(usdc), 1e8, 8);
        oracle.setAssetPriceWithDecimals(address(whype), HYPE_PRICE, PRICE_DECIMALS);

        bridgeFuse = new HyperCoreHypeBridgeFuse(MARKET_ID, address(whype), HYPE_INDEX);
        createFuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, address(whype), HYPE_INDEX);
        balanceFuse = new HyperCoreBalanceFuse(MARKET_ID);

        address[] memory fuses = new address[](2);
        fuses[0] = address(bridgeFuse);
        fuses[1] = address(createFuse);
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, address(balanceFuse));
        vm.stopPrank();

        core.setTokenInfo(HYPE_INDEX, _hypeTokenInfo(8));
        core.setCoreUserExists(address(vault), true);
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(S_TOTAL, 0));

        _grant(_standardGrants());
        _fundVault(3 ether);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Access through the vault and the adapter address
    // ---------------------------------------------------------------------------------------------------------------

    function testGetAdapterIsZeroBeforeCreationAndTheAdapterAfter() public {
        assertEq(_readAdapter(), address(0), "no adapter before the creating fuse ran");
        _createAdapter();
        address adapter = _readAdapter();
        assertTrue(adapter != address(0), "adapter stored");
        assertTrue(adapter.code.length > 0, "adapter deployed");
        assertEq(address(uint160(uint256(vm.load(address(vault), ADAPTER_SLOT)))), adapter, "same slot as the creator");
    }

    function testAdapterCreatedForTheBridgeIsBoundToTheVault() public {
        _createAdapter();
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_readAdapter());
        assertEq(adapter.VAULT(), address(vault));
        assertEq(adapter.WHYPE(), address(whype));
        assertEq(adapter.HYPE_TOKEN_INDEX(), HYPE_INDEX);
    }

    function testCallingTheFuseDirectlyOutsideTheVaultIsRefused() public {
        // Outside a delegatecall the fuse reads its own empty storage: no wiring and no grants
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                address(0)
            )
        );
        bridgeFuse.enter(HyperCoreHypeBridgeFuseEnterData({amount: 1 ether}));

        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseUnsupportedToken.selector, HYPE_INDEX)
        );
        bridgeFuse.exit(HyperCoreHypeBridgeFuseExitData({amountWei: MIN}));
    }

    function testExecuteByANonAlphaAccountIsRefused() public {
        _ready();
        FuseAction[] memory actions = _single(_enterCall(1 ether));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        vault.execute(actions);

        actions = _single(_exitCall(MIN));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, stranger));
        vault.execute(actions);
    }

    function testFuseNotAddedToTheVaultIsRefused() public {
        _ready();
        HyperCoreHypeBridgeFuse other = new HyperCoreHypeBridgeFuse(MARKET_ID, address(whype), HYPE_INDEX);
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(other), data: _enterCall(1 ether)});
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(abi.encodeWithSelector(PlasmaVault.UnsupportedFuse.selector));
        vault.execute(actions);
    }

    function testPendingSafeEntryContractRefusesBothEntries() public {
        _ready();
        HyperCorePendingSafeExecutor executor = new HyperCorePendingSafeExecutor();
        bytes memory enterData = _enterCall(1 ether);
        bytes memory exitData = _exitCall(MIN);

        FuseAction[] memory actions = _single(enterData);
        _expectNoMovement();
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(bridgeFuse),
                HyperCoreHypeBridgeFuse.enter.selector
            )
        );
        executor.execute(address(vault), actions);

        actions = _single(exitData);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(bridgeFuse),
                HyperCoreHypeBridgeFuse.exit.selector
            )
        );
        executor.execute(address(vault), actions);
    }

    /// @dev Control for the "no movement" expectations used by every refusal test: a call made inside a frame that
    ///      then reverts is still counted, so a zero count after a refusal means the call was never made
    function testCallExpectationsCountCallsOfARevertedFrame() public {
        HypeBridgeFuseTestCallThenRevert probe = new HypeBridgeFuseTestCallThenRevert();
        vm.deal(address(this), 1 ether);
        whype.deposit{value: 1 ether}();
        whype.transfer(address(probe), 1 ether);

        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.transfer.selector, stranger, 1 ether), 1);
        vm.expectRevert(HypeBridgeFuseTestCallThenRevert.CalledThenReverted.selector);
        probe.run(whype, stranger, 1 ether);
        assertEq(whype.balanceOf(stranger), 0, "the transfer was rolled back");
    }

    function testFuseDoesNotAnswerThePendingSafeMarker() public view {
        bytes4[3] memory selectors = [
            HyperCoreHypeBridgeFuse.enter.selector,
            HyperCoreHypeBridgeFuse.exit.selector,
            bytes4(0)
        ];
        for (uint256 i; i < selectors.length; ++i) {
            (bool ok, bytes memory ret) = address(bridgeFuse).staticcall(
                abi.encodeCall(IHyperCorePendingSafeFuse.isHyperCorePendingSafe, (selectors[i]))
            );
            assertFalse(ok, "the fuse has no marker function");
            assertEq(ret.length, 0, "no answer data");
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Refusals: order of the checks
    // ---------------------------------------------------------------------------------------------------------------

    function testOpenRecordIsCheckedFirstOnAVaultWithoutTheExecuteHook() public {
        _ready();
        _execute(_enterCall(1 ether));
        uint64 pendingUntil = _readRecord().pendingUntil;
        assertTrue(pendingUntil > 0, "a record is open");

        // Everything else is broken as well: no grants, no limit, capital-flow hooks unwired, adapter slot cleared
        bytes32[] memory empty = new bytes32[](0);
        _grant(empty);
        HyperCoreTestHelper.wireFlows(address(vault), address(0));
        vm.store(address(vault), ADAPTER_SLOT, bytes32(0));

        bytes memory pendingError = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            pendingUntil
        );
        _refuse(_enterCall(1 ether), pendingError);
        _refuse(_enterCall(0), pendingError);
        _refuse(_exitCall(MIN), pendingError);
        _refuse(_exitCall(0), pendingError);
    }

    function testEnterChecksTheWiringBeforeTheRoute() public {
        _ready();
        HyperCoreTestHelper.wireFlows(address(vault), address(0));
        bytes32[] memory empty = new bytes32[](0);
        _grant(empty);
        _refuse(
            _enterCall(1 ether),
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                address(0)
            )
        );
    }

    function testEnterIsRefusedWhenTheCapitalFlowHooksAreNotWired() public {
        _ready();
        HyperCoreTestHelper.wireFlows(address(vault), address(0));
        _refuse(
            _enterCall(1 ether),
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                address(0)
            )
        );
    }

    function testExitRunsOnAVaultWhoseCapitalFlowHooksAreNotWired() public {
        _ready();
        HyperCoreTestHelper.wireFlows(address(vault), address(0));
        // A mis-wired vault can still take its HYPE back
        _execute(_exitCall(MIN));
        assertEq(_readRecord().effectKind, HyperCorePendingLib.EFFECT_EVM_BALANCE, "exit ran without the wiring gate");
    }

    function testRouteChecksRunInOrderBeforeTheAmount() public {
        _ready();
        // adapter busy, amount below the minimum, no limit: the adapter check comes first
        _makeAdapterBusy();
        bytes32[] memory noCap = new bytes32[](1);
        noCap[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        _grant(noCap);
        address adapter = _readAdapter();
        bytes memory busy = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
            adapter
        );
        _refuse(_enterCall(0), busy);
        _refuse(_exitCall(0), busy);
    }

    function testAmountIsCheckedBeforeTheSendLimit() public {
        _ready();
        bytes32[] memory noCap = new bytes32[](1);
        noCap[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        _grant(noCap);
        _refuse(_enterCall(0), _belowMinimum(0));
        _refuse(_exitCall(MIN - 1), _belowMinimum(MIN - 1));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Refusals: one per check, both directions
    // ---------------------------------------------------------------------------------------------------------------

    function testUnsupportedTokenIsRefusedInBothDirections() public {
        _ready();
        bytes32[] memory other = new bytes32[](2);
        other[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX + 1, address(whype));
        other[1] = HyperCoreSubstrateLib.encodeSendCap(HYPE_INDEX, CAP);
        _grant(other);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseUnsupportedToken.selector,
            HYPE_INDEX
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    function testGrantedTokenWithAnotherEvmAssetIsRefusedInBothDirections() public {
        _ready();
        address wrongAsset = makeAddr("wrongAsset");
        bytes32[] memory wrong = new bytes32[](2);
        wrong[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, wrongAsset);
        wrong[1] = HyperCoreSubstrateLib.encodeSendCap(HYPE_INDEX, CAP);
        _grant(wrong);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseTokenMismatch.selector,
            HYPE_INDEX,
            wrongAsset
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    function testUnexpectedCoreDecimalsAreRefusedInBothDirections() public {
        _ready();
        core.setTokenInfo(HYPE_INDEX, _hypeTokenInfo(6));
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseUnexpectedCoreDecimals.selector,
            uint8(6)
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    function testVaultWithoutACoreAccountIsRefusedInBothDirections() public {
        _ready();
        core.setCoreUserExists(address(vault), false);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAccountNotActivated.selector
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    function testMissingAdapterIsRefusedInBothDirectionsBeforeTheAmount() public {
        // the adapter was never created
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterNotCreated.selector
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
        // the amount is not looked at yet: a below-minimum amount gets the same refusal
        _refuse(_enterCall(0), err);
        _refuse(_exitCall(0), err);
    }

    function testAdapterWithAnotherVaultIsRefusedInBothDirections() public {
        _ready();
        address foreign = address(new HyperCoreHypeBridgeAdapter(makeAddr("foreignVault"), address(whype), HYPE_INDEX));
        _assertMismatch(foreign);
    }

    function testAdapterWithAnotherWhypeIsRefusedInBothDirections() public {
        _ready();
        address foreign = address(
            new HyperCoreHypeBridgeAdapter(address(vault), address(new MockWrappedHype()), HYPE_INDEX)
        );
        _assertMismatch(foreign);
    }

    function testAdapterWithAnotherTokenIndexIsRefusedInBothDirections() public {
        _ready();
        address foreign = address(new HyperCoreHypeBridgeAdapter(address(vault), address(whype), HYPE_INDEX + 1));
        _assertMismatch(foreign);
    }

    function testAdapterWithoutACoreAccountIsRefusedInBothDirections() public {
        _createAdapter();
        address adapter = _readAdapter();
        core.setCoreUserExists(adapter, false);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterAccountNotActivated.selector,
            adapter
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
        // the check comes before the amount
        _refuse(_enterCall(0), err);
        _refuse(_exitCall(0), err);
    }

    function testBusyAdapterIsRefusedInBothDirections() public {
        _ready();
        _makeAdapterBusy();
        address adapter = _readAdapter();
        assertFalse(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "sanity: the adapter has an open transfer");
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector,
            adapter
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    function testEnterBelowTheMinimumIsRefusedWithoutAnyMovement() public {
        _ready();
        // 999_999 units of HyperCore is one unit short of the minimum
        _refuse(_enterCall(uint256(MIN - 1) * 1e10), _belowMinimum(MIN - 1));
        // dust below one unit of HyperCore rounds to zero
        _refuse(_enterCall(1e10 - 1), _belowMinimum(0));
        _refuse(_enterCall(0), _belowMinimum(0));
    }

    function testEnterWithAWhypeBalanceBelowTheMinimumIsRefusedAfterTheCutToTheBalance() public {
        _ready();
        _drainVaultWhype();
        _fundVault(uint256(MIN - 1) * 1e10 + 5);
        _refuse(_enterCall(100 ether), _belowMinimum(MIN - 1));
    }

    function testExitBelowTheMinimumIsRefusedWithoutAnyMovement() public {
        _ready();
        _refuse(_exitCall(MIN - 1), _belowMinimum(MIN - 1));
        _refuse(_exitCall(1), _belowMinimum(1));
        _refuse(_exitCall(0), _belowMinimum(0));
    }

    function testEnterAboveTheSendLimitIsRefused() public {
        _ready();
        _fundVault(8 ether);
        _refuse(
            _enterCall((uint256(CAP) + 1) * 1e10),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseExceedsSendCap.selector,
                uint64(CAP + 1),
                uint128(CAP)
            )
        );
    }

    function testEnterOfExactlyTheSendLimitIsAccepted() public {
        _ready();
        _fundVault(8 ether);
        _execute(_enterCall(uint256(CAP) * 1e10));
        assertEq(_readRecord().expectedBalance, uint256(CAP) * 1e10, "the limit itself is accepted");
    }

    function testExitAboveTheSendLimitIsRefused() public {
        _ready();
        _refuse(
            _exitCall(CAP + 1),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseExceedsSendCap.selector,
                uint64(CAP + 1),
                uint128(CAP)
            )
        );
    }

    function testExitOfExactlyTheSendLimitIsAccepted() public {
        _ready();
        _execute(_exitCall(CAP));
        assertEq(_readRecord().actionId, HyperCoreLib.ACTION_SPOT_SEND, "the limit itself is accepted");
    }

    function testMissingSendLimitIsRefusedInBothDirectionsAsZero() public {
        _ready();
        bytes32[] memory noCap = new bytes32[](1);
        noCap[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        _grant(noCap);
        _refuse(
            _enterCall(1 ether),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseExceedsSendCap.selector,
                uint64(1e8),
                uint128(0)
            )
        );
        _refuse(
            _exitCall(MIN),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseExceedsSendCap.selector,
                MIN,
                uint128(0)
            )
        );
    }

    function testExitAboveTheFreeBalanceIsRefused() public {
        _ready();
        // total 10 HYPE, 4 on hold: 6 are free
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(S_TOTAL, 400_000_000));
        _refuse(
            _exitCall(600_000_001),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInsufficientBalance.selector,
                uint256(600_000_000),
                uint256(600_000_001)
            )
        );
    }

    function testExitOfExactlyTheFreeBalanceIsAccepted() public {
        _ready();
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(S_TOTAL, 400_000_000));
        _execute(_exitCall(600_000_000));
        assertEq(_readRecord().effectKind, HyperCorePendingLib.EFFECT_EVM_BALANCE, "all free HYPE can leave");
    }

    function testExitWhoseValueExceedsTheLiveValueIsRefused() public {
        _ready();
        // 10 HYPE are worth 400 USD; a perp deficit of 300 USD leaves 100 USD, while 5 HYPE are worth 200 USD
        // the NAV jump breaker is widened: this test is about the transit check, not about the breaker
        bytes32[] memory withUsdc = new bytes32[](4);
        withUsdc[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        withUsdc[1] = HyperCoreSubstrateLib.encodeSendCap(HYPE_INDEX, CAP);
        withUsdc[2] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, address(usdc));
        withUsdc[3] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps, 10_000);
        _grant(withUsdc);
        core.setAccountMarginSummary(
            HyperCoreLib.NATIVE_PERP_DEX,
            address(vault),
            HyperCoreMockState.AccountMarginSummary({accountValue: -300e6, marginUsed: 0, ntlPos: 0, rawUsd: 0})
        );
        _refuse(
            _exitCall(500_000_000),
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseTransitExceedsValue.selector,
                _wad(S_TOTAL) - 300e18,
                _wad(500_000_000)
            )
        );
    }

    function testInvalidWindowAndTimeoutConfigAreRefusedInBothDirections() public {
        _ready();
        bytes32[] memory badWindow = _grantsWith(
            HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 1)
        );
        _grant(badWindow);
        bytes memory windowError = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInvalidWindow.selector,
            uint240(1)
        );
        _refuse(_enterCall(1 ether), windowError);
        _refuse(_exitCall(MIN), windowError);

        bytes32[] memory badTimeout = _grantsWith(
            HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds, 59)
        );
        _grant(badTimeout);
        bytes memory timeoutError = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInvalidTimeout.selector,
            uint240(59)
        );
        _refuse(_enterCall(1 ether), timeoutError);
        _refuse(_exitCall(MIN), timeoutError);
    }

    function testWindowAboveUint64IsRefusedInBothDirectionsWithNothingMoved() public {
        _ready();
        uint240 tooLarge = uint240(type(uint64).max) + 1;
        _grant(
            _grantsWith(
                HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, tooLarge)
            )
        );
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInvalidWindow.selector,
            tooLarge
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
        _assertAdapterIdleAndNoRecord();
    }

    function testTimeoutAboveUint64IsRefusedInBothDirectionsWithNothingMoved() public {
        _ready();
        uint240 tooLarge = uint240(type(uint64).max) + 1;
        _grant(
            _grantsWith(
                HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds, tooLarge)
            )
        );
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInvalidTimeout.selector,
            tooLarge
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
        _assertAdapterIdleAndNoRecord();
    }

    function testWholeBalanceOnHoldIsRefusedAsZeroAvailable() public {
        _ready();
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInsufficientBalance.selector,
            uint256(0),
            uint256(MIN)
        );
        // everything on hold
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(S_TOTAL, S_TOTAL));
        _refuse(_exitCall(MIN), err);
        // hold above total (the free balance is floored at zero, not an underflow)
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(S_TOTAL, S_TOTAL + 5));
        _refuse(_exitCall(MIN), err);
    }

    function testConstructorRefusesAZeroMarketIdAndAZeroWhype() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseInvalidMarketId.selector)
        );
        new HyperCoreHypeBridgeFuse(0, address(whype), HYPE_INDEX);

        vm.expectRevert(abi.encodeWithSelector(HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseZeroAddress.selector));
        new HyperCoreHypeBridgeFuse(MARKET_ID, address(0), HYPE_INDEX);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Market limit: a refusal that comes after the funds moved
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev The market limit is checked by the vault after the fuse returned, so this refusal comes after the WHYPE
    ///      transfer, `startToCore` and the native deposit to the system address. The generic "no movement" helper
    ///      cannot be used: here the calls must happen, and the revert must undo all of them.
    function testEnterAboveTheMarketLimitRevertsAfterTheCallsAndRollsEverythingBack() public {
        _ready();
        address adapter = _readAdapter();
        _setMarketLimit(0);
        uint64 a = 100_000_000;
        uint256 aEvm = uint256(a) * 1e10;
        uint256 vaultWhypeBefore = whype.balanceOf(address(vault));
        uint256 systemBalanceBefore = HYPE_SYSTEM.balance;

        // the calls were reached (a call of a frame that then reverts is still counted)
        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.transfer.selector, adapter, aEvm), 1);
        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.withdraw.selector, aEvm), 1);
        vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToCore.selector, a), 1);
        vm.expectCall(HYPE_SYSTEM, aEvm, bytes(""), 1);

        FuseAction[] memory actions = _single(_enterCall(aEvm));
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                AssetDistributionProtectionLib.MarketLimitExceeded.selector,
                MARKET_ID,
                (_wad(S_TOTAL) + _wad(a)) / 1e12,
                uint256(0)
            )
        );
        vault.execute(actions);

        // everything was rolled back
        assertEq(whype.balanceOf(address(vault)), vaultWhypeBefore, "WHYPE of the vault restored");
        assertEq(whype.balanceOf(adapter), 0, "no WHYPE left on the adapter");
        assertEq(adapter.balance, 0, "no native HYPE left on the adapter");
        assertEq(HYPE_SYSTEM.balance, systemBalanceBefore, "nothing reached the system address");
        assertEq(writer.callCount(), 0, "no CoreWriter action");
        assertTrue(IHyperCoreHypeBridgeAdapter(adapter).isIdle(), "adapter idle again");
        _assertAdapterIdleAndNoRecord();
    }

    function testEnterPassesOnceTheMarketLimitIsRaised() public {
        _ready();
        address adapter = _readAdapter();
        _setMarketLimit(0);
        uint64 a = 100_000_000;
        uint256 aEvm = uint256(a) * 1e10;

        // refused at the limit that was set
        FuseAction[] memory refused = _single(_enterCall(aEvm));
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                AssetDistributionProtectionLib.MarketLimitExceeded.selector,
                MARKET_ID,
                (_wad(S_TOTAL) + _wad(a)) / 1e12,
                uint256(0)
            )
        );
        vault.execute(refused);

        // the same enter goes through with fresh expectations once the limit allows the whole vault
        _setMarketLimit(1e18);
        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.transfer.selector, adapter, aEvm), 1);
        vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToCore.selector, a), 1);
        vm.expectCall(HYPE_SYSTEM, aEvm, bytes(""), 1);
        _execute(_enterCall(aEvm));

        assertEq(whype.balanceOf(address(vault)), 3 ether - aEvm, "the WHYPE left the vault");
        assertEq(HYPE_SYSTEM.balance, aEvm, "native HYPE reached the system address");
        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(adapter).getTransfer();
        assertEq(uint8(transfer.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        assertEq(transfer.amount, a);
        assertEq(_readRecord().expectedBalance, aEvm, "the record was opened");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Record fields: bound to the adapter's delivered counter
    // ---------------------------------------------------------------------------------------------------------------

    function testEnterReadsTheAdapterCounterBeforeTheFundsMove() public {
        _ready();
        address adapter = _readAdapter();
        uint256 aEvm = 1 ether;
        vm.expectCall(
            adapter,
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.balanceOf.selector, address(vault)),
            1
        );
        _execute(_enterCall(aEvm));

        Record memory record = _readRecord();
        assertEq(record.effectKind, HyperCorePendingLib.EFFECT_EVM_BALANCE);
        assertEq(record.effectEvmAsset, adapter, "effect asset is the adapter");
        assertEq(record.effectTokenIndex, 0);
        assertEq(record.expectedBalance, aEvm, "counter before (zero) plus aEvm");
    }

    function testExitReadsTheAdapterCounterBeforeTheActionIsSent() public {
        _ready();
        address adapter = _readAdapter();
        uint64 a = 150_000_000;
        vm.expectCall(
            adapter,
            abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.balanceOf.selector, address(vault)),
            1
        );
        _execute(_exitCall(a));

        Record memory record = _readRecord();
        assertEq(record.effectKind, HyperCorePendingLib.EFFECT_EVM_BALANCE);
        assertEq(record.effectEvmAsset, adapter, "effect asset is the adapter");
        assertEq(record.effectTokenIndex, 0);
        assertEq(record.expectedBalance, uint256(a) * 1e10, "counter before (zero) plus aEvm");
    }

    function testSecondExitStartsFromTheCounterOfTheFirstDelivery() public {
        _ready();
        address adapter = _readAdapter();
        uint64 a1 = 120_000_000;
        _execute(_exitCall(a1));
        _deliverExit(a1);
        uint256 delivered = IHyperCoreHypeBridgeAdapter(adapter).balanceOf(address(vault));
        assertEq(delivered, uint256(a1) * 1e10, "sanity: the adapter counted its delivery");
        assertEq(whype.balanceOf(address(vault)), 3 ether + delivered, "sanity: the WHYPE arrived");

        uint64 a2 = 70_000_000;
        _execute(_exitCall(a2));
        assertEq(_readRecord().expectedBalance, delivered + uint256(a2) * 1e10, "counter plus the new aEvm");
        assertEq(_readRecord().effectEvmAsset, adapter);
    }

    function testEnterAfterADeliveryStartsFromTheCounterOfThatDelivery() public {
        _ready();
        address adapter = _readAdapter();
        uint64 a1 = 120_000_000;
        _execute(_exitCall(a1));
        _deliverExit(a1);
        uint256 delivered = uint256(a1) * 1e10;

        uint256 aEvm = 1 ether;
        _execute(_enterCall(aEvm));
        assertEq(_readRecord().expectedBalance, delivered + aEvm, "counter plus the new aEvm");
        assertEq(_readRecord().effectEvmAsset, adapter);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Enter: HyperEVM to HyperCore
    // ---------------------------------------------------------------------------------------------------------------

    function testEnterRoundsDownToWholeCoreUnitsAndKeepsTheDust() public {
        _ready();
        address adapter = _readAdapter();
        // 1.234567890123456789 WHYPE: 123_456_789 units of HyperCore and 123_456_789 wei of dust
        uint256 requested = 1_234_567_890_123_456_789;
        uint64 a = 123_456_789;
        uint256 aEvm = uint256(a) * 1e10;

        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.transfer.selector, adapter, aEvm), 1);
        vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToCore.selector, a), 1);
        vm.expectEmit(true, true, true, true, address(vault));
        emit HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseEnter(address(bridgeFuse), adapter, aEvm, a);
        _execute(_enterCall(requested));

        assertEq(whype.balanceOf(address(vault)), 3 ether - aEvm, "the vault paid the rounded amount only");
        assertEq(whype.balanceOf(adapter), 0, "the adapter unwrapped what it received");
        assertEq(HYPE_SYSTEM.balance, aEvm, "native HYPE went to the system address");
        assertEq(writer.callCount(), 0, "no CoreWriter action on the way in: the adapter forwards after the credit");
    }

    function testEnterTakesAtMostTheWhypeBalanceOfTheVault() public {
        _ready();
        address adapter = _readAdapter();
        _execute(_enterCall(100 ether));

        assertEq(whype.balanceOf(address(vault)), 0, "the whole balance was taken");
        assertEq(HYPE_SYSTEM.balance, 3 ether);
        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(adapter).getTransfer();
        assertEq(transfer.amount, 300_000_000, "3 WHYPE are 300_000_000 units of HyperCore");
    }

    function testEnterAtExactlyTheMinimumIsAccepted() public {
        _ready();
        _execute(_enterCall(uint256(MIN) * 1e10));
        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(_readAdapter())
            .getTransfer();
        assertEq(transfer.amount, MIN);
    }

    function testEnterStartsTheAdapterTransferWithTheBaseline() public {
        _ready();
        address adapter = _readAdapter();
        // the adapter's HyperCore account already holds 0.7 HYPE
        core.setSpotBalance(adapter, HYPE_INDEX, _spot(70_000_000, 0));
        _execute(_enterCall(1 ether));

        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(adapter).getTransfer();
        assertEq(uint8(transfer.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit));
        assertEq(transfer.amount, 100_000_000);
        assertEq(transfer.coreBaseline, 70_000_000, "baseline B is the adapter's balance before the credit");
        assertEq(transfer.startedAt, block.timestamp);
        assertEq(transfer.evmBaseline, 0);
    }

    function testEnterRecordIsReadFromTheVaultStorage() public {
        _ready();
        address adapter = _readAdapter();
        core.setL1BlockNumber(777);
        uint64 a = 250_000_000;
        uint256 aEvm = uint256(a) * 1e10;
        _execute(_enterCall(aEvm));

        Record memory record = _readRecord();
        assertEq(record.actionClass, uint8(HyperCorePendingLib.ActionClass.Transfer));
        assertEq(record.actionId, 0, "enter sends no CoreWriter action");
        assertEq(
            record.payloadHash,
            keccak256(abi.encode(HYPE_INDEX, aEvm)),
            "payload hash binds token and wei amount"
        );
        assertEq(
            record.effectKind,
            HyperCorePendingLib.EFFECT_EVM_BALANCE,
            "settles on the adapter's delivered counter"
        );
        assertEq(record.effectTokenIndex, 0, "the counter is not a HyperCore token");
        assertEq(record.effectEvmAsset, adapter, "the effect asset is the vault's adapter");
        assertEq(record.expectedBalance, aEvm, "counter before the transfer (zero) plus aEvm");
        assertEq(record.cachedValueWad, _wad(S_TOTAL) + _wad(a), "S + A");
        assertEq(record.pendingUntil, block.timestamp + 2, "default transfer window");
        assertEq(record.timeoutAt, block.timestamp + 2 + 600, "default timeout");
        assertEq(record.enqueuedL1Block, 777);
        assertTrue(adapter != address(0));
    }

    function testEnterUsesTheConfiguredWindowAndTimeout() public {
        _ready();
        bytes32[] memory grants = new bytes32[](4);
        grants[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        grants[1] = HyperCoreSubstrateLib.encodeSendCap(HYPE_INDEX, CAP);
        grants[2] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 30);
        grants[3] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds, 900);
        _grant(grants);
        _execute(_enterCall(1 ether));

        Record memory record = _readRecord();
        assertEq(record.pendingUntil, block.timestamp + 30);
        assertEq(record.timeoutAt, block.timestamp + 30 + 900);
    }

    function testEnterBooksTheValueOfTheTransferInTheMarket() public {
        _ready();
        _execute(_enterCall(1 ether));
        // the vault's underlying is USDC at 1 USD: the market holds S + A in 6 decimals
        assertEq(vault.totalAssetsInMarket(MARKET_ID), (_wad(S_TOTAL) + _wad(100_000_000)) / 1e12);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Exit: HyperCore to HyperEVM
    // ---------------------------------------------------------------------------------------------------------------

    function testExitSendsTheSpotSendActionOfTheVaultToTheAdapter() public {
        _ready();
        address adapter = _readAdapter();
        uint64 a = 200_000_000;
        bytes memory expected = abi.encodePacked(
            bytes1(0x01),
            bytes3(uint24(6)),
            abi.encode(adapter, uint64(HYPE_INDEX), a)
        );

        vm.expectCall(address(writer), abi.encodeWithSelector(MockCoreWriter.sendRawAction.selector, expected), 1);
        vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToEvm.selector, a), 1);
        vm.expectEmit(true, true, true, true, address(vault));
        emit HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseExit(address(bridgeFuse), adapter, a, uint256(a) * 1e10);
        _execute(_exitCall(a));

        assertEq(writer.callCount(), 1, "exactly one action");
        assertEq(writer.lastAction(), expected, "spotSend(adapter, HYPE, a) from the vault's account");
        assertEq(whype.balanceOf(address(vault)), 3 ether, "no WHYPE moved on the way out");
    }

    function testExitStartsTheAdapterTransferWithBothBaselines() public {
        _ready();
        address adapter = _readAdapter();
        core.setSpotBalance(adapter, HYPE_INDEX, _spot(30_000_000, 0));
        vm.deal(adapter, 5 wei);
        _execute(_exitCall(200_000_000));

        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(adapter).getTransfer();
        assertEq(uint8(transfer.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit));
        assertEq(transfer.amount, 200_000_000);
        assertEq(transfer.coreBaseline, 30_000_000);
        assertEq(transfer.evmBaseline, 5, "native baseline E");
    }

    function testExitRecordIsReadFromTheVaultStorage() public {
        _ready();
        uint64 a = 200_000_000;
        _execute(_exitCall(a));

        Record memory record = _readRecord();
        bytes memory payload = abi.encodePacked(
            bytes1(0x01),
            bytes3(uint24(6)),
            abi.encode(_readAdapter(), uint64(HYPE_INDEX), a)
        );
        assertEq(record.actionClass, uint8(HyperCorePendingLib.ActionClass.Transfer));
        assertEq(record.actionId, HyperCoreLib.ACTION_SPOT_SEND);
        assertEq(record.payloadHash, keccak256(payload), "hash of the action bytes");
        assertEq(
            record.effectKind,
            HyperCorePendingLib.EFFECT_EVM_BALANCE,
            "settles on the adapter's delivered counter"
        );
        assertEq(record.effectTokenIndex, 0);
        assertEq(record.effectEvmAsset, _readAdapter(), "the effect asset is the vault's adapter, not WHYPE");
        assertEq(record.expectedBalance, uint256(a) * 1e10, "counter before the transfer (zero) plus aEvm");
        assertEq(record.cachedValueWad, _wad(S_TOTAL) - _wad(a), "S - A");
        assertEq(record.pendingUntil, block.timestamp + 2);
        assertEq(record.timeoutAt, block.timestamp + 2 + 600);
    }

    function testExitOfTheWholeBalanceBooksZero() public {
        _ready();
        core.setSpotBalance(address(vault), HYPE_INDEX, _spot(CAP, 0));
        _execute(_exitCall(CAP));
        assertEq(_readRecord().cachedValueWad, 0, "S - A is zero when all HYPE leaves");
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 0);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Value reported inside the window
    // ---------------------------------------------------------------------------------------------------------------

    function testBalanceFuseReportsTheRememberedValueAfterEnter() public {
        _ready();
        _execute(_enterCall(1 ether));
        uint256 remembered = (_wad(S_TOTAL) + _wad(100_000_000)) / 1e12;
        assertEq(vault.totalAssetsInMarket(MARKET_ID), remembered);

        // the live reading moves (HYPE gets dearer), the report inside the window does not: the live value differs
        // from the remembered one, so a refresh that read live data would show it
        oracle.setAssetPriceWithDecimals(address(whype), HYPE_PRICE_MOVED, PRICE_DECIMALS);
        uint256 liveAtNewPrice = (_wadAt(S_TOTAL, HYPE_PRICE_MOVED)) / 1e12;
        assertTrue(liveAtNewPrice != remembered, "sanity: the live value differs from the remembered one");
        _refreshMarket();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), remembered, "cached value while the record is open");

        // control: once the record is settled the market reports the live value at the new price
        _passTheTimeout();
        _refreshMarket();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), liveAtNewPrice, "live value after the settlement");
    }

    function testBalanceFuseReportsTheLoweredValueAfterExit() public {
        _ready();
        _execute(_exitCall(200_000_000));
        uint256 remembered = (_wad(S_TOTAL) - _wad(200_000_000)) / 1e12;
        assertEq(vault.totalAssetsInMarket(MARKET_ID), remembered, "S - A in the market");

        // HYPE gets dearer: the live value differs from `S - A`, the report inside the window does not
        oracle.setAssetPriceWithDecimals(address(whype), HYPE_PRICE_MOVED, PRICE_DECIMALS);
        uint256 liveAtNewPrice = _wadAt(S_TOTAL, HYPE_PRICE_MOVED) / 1e12;
        assertTrue(liveAtNewPrice != remembered, "sanity: the live value differs from the remembered one");
        _refreshMarket();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), remembered, "cached value while the record is open");

        // control: once the record is settled the market reports the live value at the new price
        _passTheTimeout();
        _refreshMarket();
        assertEq(vault.totalAssetsInMarket(MARKET_ID), liveAtNewPrice, "live value after the settlement");
    }

    function testSecondEntryIsBlockedWhileTheRecordIsOpenInBothOrders() public {
        _ready();
        _execute(_enterCall(1 ether));
        uint64 pendingUntil = _readRecord().pendingUntil;
        bytes memory err = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil);
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Sets the limit of market 55 as a share of the vault value (1e18 = 100%) and activates the limits
    function _setMarketLimit(uint256 percentage_) private {
        MarketLimit[] memory limits = new MarketLimit[](1);
        limits[0] = MarketLimit({marketId: MARKET_ID, limitInPercentage: percentage_});
        vm.startPrank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setupMarketsLimits(limits);
        PlasmaVaultGovernance(address(vault)).activateMarketsLimits();
        vm.stopPrank();
    }

    function _assertAdapterIdleAndNoRecord() private view {
        IHyperCoreHypeBridgeAdapter.TransferState memory transfer = IHyperCoreHypeBridgeAdapter(_readAdapter())
            .getTransfer();
        assertEq(uint8(transfer.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "no transfer on the adapter");
        assertEq(transfer.amount, 0);
        Record memory record = _readRecord();
        assertEq(record.pendingUntil, 0, "no record");
        assertEq(record.actionClass, 0);
        assertEq(record.payloadHash, bytes32(0));
        assertEq(record.expectedBalance, 0);
    }

    function _refreshMarket() private {
        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(markets);
    }

    /// @dev Moves past the window, the timeout and a later HyperCore block so the open record is settled
    function _passTheTimeout() private {
        Record memory record = _readRecord();
        vm.warp(uint256(record.timeoutAt) + 1);
        core.setL1BlockNumber(record.enqueuedL1Block + 1);
    }

    /// @dev Plays the closing of an exit through the operator: the credit on the adapter's HyperCore account, the
    ///      bridge-out, the native delivery and the payment, then lets the record settle on the adapter's counter
    function _deliverExit(uint64 amount_) private {
        address adapter = _readAdapter();
        core.setSpotBalance(adapter, HYPE_INDEX, _spot(amount_, 0));
        vm.prank(TestAddresses.ALPHA);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();
        core.setSpotBalance(adapter, HYPE_INDEX, _spot(0, 0));
        vm.deal(adapter, uint256(amount_) * 1e10);
        vm.prank(TestAddresses.ALPHA);
        IHyperCoreHypeBridgeAdapter(adapter).finalize();

        Record memory record = _readRecord();
        vm.warp(uint256(record.pendingUntil) + 1);
        core.setL1BlockNumber(record.enqueuedL1Block + 1);
    }

    function _assertMismatch(address foreign_) private {
        vm.store(address(vault), ADAPTER_SLOT, bytes32(uint256(uint160(foreign_))));
        core.setCoreUserExists(foreign_, true);
        bytes memory err = abi.encodeWithSelector(
            HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterMismatch.selector,
            foreign_
        );
        _refuse(_enterCall(1 ether), err);
        _refuse(_exitCall(MIN), err);
        // the check comes before the amount
        _refuse(_enterCall(0), err);
        _refuse(_exitCall(0), err);
    }

    function _belowMinimum(uint64 amount_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAmountBelowMinimum.selector,
                amount_,
                HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS
            );
    }

    /// @dev Calls that would move funds or send an action must not happen in a refused call
    function _expectNoMovement() private {
        // a counted expectation can be set once per test: the first refusal arms it for the rest of the test
        if (noMovementArmed) {
            return;
        }
        noMovementArmed = true;
        vm.expectCall(address(writer), abi.encodeWithSelector(MockCoreWriter.sendRawAction.selector), 0);
        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.transfer.selector), 0);
        vm.expectCall(address(whype), abi.encodeWithSelector(MockWrappedHype.withdraw.selector), 0);
        address adapter = _readAdapter();
        if (adapter != address(0)) {
            vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToCore.selector), 0);
            vm.expectCall(adapter, abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.startToEvm.selector), 0);
        }
    }

    function _refuse(bytes memory data_, bytes memory revertData_) private {
        FuseAction[] memory actions = _single(data_);
        _expectNoMovement();
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(actions);
    }

    function _execute(bytes memory data_) private {
        FuseAction[] memory actions = _single(data_);
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    function _single(bytes memory data_) private view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(bridgeFuse), data: data_});
    }

    function _enterCall(uint256 amount_) private pure returns (bytes memory) {
        return abi.encodeCall(HyperCoreHypeBridgeFuse.enter, (HyperCoreHypeBridgeFuseEnterData({amount: amount_})));
    }

    function _exitCall(uint64 amountWei_) private pure returns (bytes memory) {
        return abi.encodeCall(HyperCoreHypeBridgeFuse.exit, (HyperCoreHypeBridgeFuseExitData({amountWei: amountWei_})));
    }

    /// @dev Creates the adapter the way production does: the creating fuse runs through `execute`
    function _createAdapter() private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(createFuse),
            data: abi.encodeCall(HyperCoreHypeBridgeCreateFuse.enter, ())
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    /// @dev Adapter created and its HyperCore account activated
    function _ready() private {
        _createAdapter();
        core.setCoreUserExists(_readAdapter(), true);
    }

    /// @dev Opens a transfer on the adapter without a record in the vault (the vault calls its adapter directly)
    function _makeAdapterBusy() private {
        address adapter = _readAdapter();
        vm.startPrank(address(vault));
        whype.transfer(adapter, 1e17);
        IHyperCoreHypeBridgeAdapter(adapter).startToCore(uint64(1e7));
        vm.stopPrank();
    }

    function _readAdapter() private view returns (address) {
        ReadResult memory result = UniversalReader(address(vault)).read(
            address(bridgeFuse),
            abi.encodeCall(HyperCoreHypeBridgeFuse.getAdapter, ())
        );
        return abi.decode(result.data, (address));
    }

    function _fundVault(uint256 amount_) private {
        vm.deal(address(this), amount_);
        whype.deposit{value: amount_}();
        whype.transfer(address(vault), amount_);
    }

    function _drainVaultWhype() private {
        uint256 balance = whype.balanceOf(address(vault));
        vm.prank(address(vault));
        whype.transfer(address(this), balance);
    }

    function _standardGrants() private view returns (bytes32[] memory grants) {
        grants = new bytes32[](2);
        grants[0] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_INDEX, address(whype));
        grants[1] = HyperCoreSubstrateLib.encodeSendCap(HYPE_INDEX, CAP);
    }

    function _grantsWith(bytes32 extra_) private view returns (bytes32[] memory grants) {
        bytes32[] memory standard = _standardGrants();
        grants = new bytes32[](standard.length + 1);
        for (uint256 i; i < standard.length; ++i) {
            grants[i] = standard[i];
        }
        grants[standard.length] = extra_;
    }

    function _grant(bytes32[] memory substrates_) private {
        bytes32[] memory withFloor = NavJumpFloorFixture.withFloor(substrates_);
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault, MARKET_ID, withFloor);
    }

    function _hypeTokenInfo(uint8 weiDecimals_) private view returns (HyperCoreMockState.TokenInfo memory) {
        return
            HyperCoreMockState.TokenInfo({
                name: "HYPE",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(whype),
                szDecimals: 2,
                weiDecimals: weiDecimals_,
                evmExtraWeiDecimals: 10
            });
    }

    function _spot(uint64 total_, uint64 hold_) private pure returns (HyperCoreMockState.SpotBalance memory) {
        return HyperCoreMockState.SpotBalance({total: total_, hold: hold_, entryNtl: 0});
    }

    /// @dev Value of `units_` HyperCore units of HYPE in WAD, computed from the test price and not from the library
    function _wad(uint64 units_) private pure returns (uint256) {
        return _wadAt(units_, HYPE_PRICE);
    }

    function _wadAt(uint64 units_, uint256 price_) private pure returns (uint256) {
        return (uint256(units_) * price_ * 1e18) / 1e16;
    }

    /// @dev Reads `HyperCorePendingLib.PendingAction` from the fixed storage slot of the vault
    function _readRecord() private view returns (Record memory record) {
        bytes32 slot0 = vm.load(address(vault), PENDING_SLOT);
        record.pendingUntil = uint64(uint256(slot0));
        record.enqueuedL1Block = uint64(uint256(slot0) >> 64);
        record.actionClass = uint8(uint256(slot0) >> 192);
        record.actionId = uint24(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 1))) >> 64);
        record.payloadHash = vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 2));
        record.cachedValueWad = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 4)));
        uint256 slot6 = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 6)));
        record.effectKind = uint8(slot6);
        record.effectTokenIndex = uint64(slot6 >> 8);
        record.effectEvmAsset = address(uint160(slot6 >> 72));
        record.timeoutAt = uint64(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 7))));
        record.expectedBalance = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 8)));
    }
}
