// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {HyperCoreHypeBridgeCreateFuse} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeCreateFuse.sol";
import {HyperCoreHypeBridgeFuse} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCoreHypeBridgeAdapter} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeAdapter.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreTestPriceOracle} from "./HyperCoreSendFuseTest.t.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";
import {HyperCoreTestHelper, HyperCoreMockUsdc} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {MockWrappedHype} from "./mocks/MockWrappedHype.sol";
import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title HyperCoreHypeBridgeCreateFuseTest
/// @notice Unit tests of `HyperCoreHypeBridgeCreateFuse` through a real vault: constructor, creation of the adapter by
///         `execute`, the shared storage slot with `HyperCoreHypeBridgeFuse`, repeated calls, refusals and access.
contract HyperCoreHypeBridgeCreateFuseTest is Test {
    uint256 private constant MARKET_ID = 55;
    uint64 private constant HYPE_INDEX = 150;
    bytes32 private constant ADAPTER_SLOT = 0x5f7e6436e07acdcd2dc8d34cc28c3ece6f14dff189bcb815fff03f55af8b0000;

    event HyperCoreHypeBridgeCreateFuseAdapterCreated(
        address version,
        address adapter,
        address whype,
        uint64 hypeTokenIndex
    );

    PlasmaVault private vault;
    HyperCoreMockUsdc private usdc;
    MockWrappedHype private whype;
    HyperCoreTestPriceOracle private oracle;
    HyperCoreHypeBridgeCreateFuse private createFuse;
    HyperCoreHypeBridgeFuse private bridgeFuse;

    function setUp() public {
        HyperCoreTestHelper.etchPrecompiles(vm);
        HyperCoreTestHelper.etchCoreWriter(vm);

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

        whype = new MockWrappedHype();
        oracle = new HyperCoreTestPriceOracle();
        oracle.setAssetPriceWithDecimals(address(usdc), 1e8, 8);
        oracle.setAssetPriceWithDecimals(address(whype), 40e8, 8);
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(oracle));

        createFuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, address(whype), HYPE_INDEX);
        bridgeFuse = new HyperCoreHypeBridgeFuse(MARKET_ID, address(whype), HYPE_INDEX);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory fuses = new address[](2);
        fuses[0] = address(createFuse);
        fuses[1] = address(bridgeFuse);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, address(new HyperCoreBalanceFuse(MARKET_ID)));
        vm.stopPrank();

        _grant(HYPE_INDEX, address(whype));
    }

    // ------------------------------------------------------------------
    // constructor
    // ------------------------------------------------------------------

    function testConstructorStoresImmutables() public view {
        assertEq(createFuse.VERSION(), address(createFuse));
        assertEq(createFuse.MARKET_ID(), MARKET_ID);
        assertEq(createFuse.WHYPE(), address(whype));
        assertEq(createFuse.HYPE_TOKEN_INDEX(), HYPE_INDEX);
    }

    function testConstructorRevertsOnZeroMarketId() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseInvalidMarketId.selector)
        );
        new HyperCoreHypeBridgeCreateFuse(0, address(whype), HYPE_INDEX);
    }

    function testConstructorRevertsOnZeroWhype() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseZeroAddress.selector)
        );
        new HyperCoreHypeBridgeCreateFuse(MARKET_ID, address(0), HYPE_INDEX);
    }

    // ------------------------------------------------------------------
    // creation
    // ------------------------------------------------------------------

    function testEnterCreatesAdapterBoundToVaultWhypeAndIndex() public {
        address predicted = vm.computeCreateAddress(address(vault), vm.getNonce(address(vault)));
        assertEq(predicted.code.length, 0);

        _create();

        assertGt(predicted.code.length, 0);
        HyperCoreHypeBridgeAdapter adapter = HyperCoreHypeBridgeAdapter(payable(predicted));
        assertEq(adapter.VAULT(), address(vault));
        assertTrue(adapter.VAULT() != address(createFuse));
        assertTrue(adapter.VAULT() != TestAddresses.ALPHA);
        assertEq(adapter.WHYPE(), createFuse.WHYPE());
        assertEq(adapter.HYPE_TOKEN_INDEX(), createFuse.HYPE_TOKEN_INDEX());
    }

    function testEnterWritesPinnedSlotOfVaultAndBridgeFuseReadsTheSameAddress() public {
        address predicted = vm.computeCreateAddress(address(vault), vm.getNonce(address(vault)));
        assertEq(vm.load(address(vault), ADAPTER_SLOT), bytes32(0));
        assertEq(_bridgeAdapter(), address(0));

        _create();

        assertEq(vm.load(address(vault), ADAPTER_SLOT), bytes32(uint256(uint160(predicted))));
        assertEq(_bridgeAdapter(), predicted);
        // The fuse itself holds nothing.
        assertEq(vm.load(address(createFuse), ADAPTER_SLOT), bytes32(0));
    }

    function testEnterEmitsExactEventFromVault() public {
        address predicted = vm.computeCreateAddress(address(vault), vm.getNonce(address(vault)));

        vm.expectEmit(true, true, true, true, address(vault));
        emit HyperCoreHypeBridgeCreateFuseAdapterCreated(address(createFuse), predicted, address(whype), HYPE_INDEX);
        _create();
    }

    function testEnterIncrementsVaultNonceOnce() public {
        uint256 nonceBefore = vm.getNonce(address(vault));
        _create();
        assertEq(vm.getNonce(address(vault)), nonceBefore + 1);
    }

    // ------------------------------------------------------------------
    // repeated calls
    // ------------------------------------------------------------------

    function testRepeatedEnterChangesNothing() public {
        _create();
        bytes32 slotBefore = vm.load(address(vault), ADAPTER_SLOT);
        uint256 nonceBefore = vm.getNonce(address(vault));

        vm.recordLogs();
        _create();

        assertEq(vm.load(address(vault), ADAPTER_SLOT), slotBefore);
        assertEq(vm.getNonce(address(vault)), nonceBefore);
        assertEq(_countCreatedEvents(vm.getRecordedLogs()), 0);
    }

    function testSecondCreateFuseWithOtherValuesChangesNothing() public {
        _create();
        bytes32 slotBefore = vm.load(address(vault), ADAPTER_SLOT);
        uint256 nonceBefore = vm.getNonce(address(vault));

        // Other WHYPE and other index, none of them granted: the early return does not read grants.
        HyperCoreHypeBridgeCreateFuse other = new HyperCoreHypeBridgeCreateFuse(
            MARKET_ID,
            address(new MockWrappedHype()),
            HYPE_INDEX + 1
        );
        address[] memory fuses = new address[](1);
        fuses[0] = address(other);
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);

        vm.recordLogs();
        _executeEnter(address(other));

        assertEq(vm.load(address(vault), ADAPTER_SLOT), slotBefore);
        assertEq(vm.getNonce(address(vault)), nonceBefore);
        assertEq(_countCreatedEvents(vm.getRecordedLogs()), 0);
        assertEq(_bridgeAdapter(), address(uint160(uint256(slotBefore))));
    }

    // ------------------------------------------------------------------
    // refusals
    // ------------------------------------------------------------------

    function testEnterWithoutSpotTokenGrantRevertsAndCreatesNothing() public {
        PlasmaVault bare = _deployVaultWithoutGrant();
        HyperCoreHypeBridgeCreateFuse fuse = _addCreateFuse(bare, address(whype), HYPE_INDEX);
        address predicted = vm.computeCreateAddress(address(bare), vm.getNonce(address(bare)));
        uint256 nonceBefore = vm.getNonce(address(bare));

        _expectExecuteRevert(
            bare,
            fuse,
            abi.encodeWithSelector(
                HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseUnsupportedToken.selector,
                HYPE_INDEX
            )
        );

        assertEq(vm.load(address(bare), ADAPTER_SLOT), bytes32(0));
        assertEq(predicted.code.length, 0);
        assertEq(vm.getNonce(address(bare)), nonceBefore);
    }

    function testEnterWithGrantOfOtherTokenIndexReverts() public {
        PlasmaVault bare = _deployVaultWithoutGrant();
        _grantOn(bare, HYPE_INDEX + 1, address(whype));
        HyperCoreHypeBridgeCreateFuse fuse = _addCreateFuse(bare, address(whype), HYPE_INDEX);
        address predicted = vm.computeCreateAddress(address(bare), vm.getNonce(address(bare)));

        _expectExecuteRevert(
            bare,
            fuse,
            abi.encodeWithSelector(
                HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseUnsupportedToken.selector,
                HYPE_INDEX
            )
        );

        assertEq(vm.load(address(bare), ADAPTER_SLOT), bytes32(0));
        assertEq(predicted.code.length, 0);
    }

    function testEnterWithOtherEvmAssetRevertsAndCreatesNothing() public {
        PlasmaVault bare = _deployVaultWithoutGrant();
        address otherAsset = makeAddr("OTHER_ASSET");
        _grantOn(bare, HYPE_INDEX, otherAsset);
        HyperCoreHypeBridgeCreateFuse fuse = _addCreateFuse(bare, address(whype), HYPE_INDEX);
        address predicted = vm.computeCreateAddress(address(bare), vm.getNonce(address(bare)));
        uint256 nonceBefore = vm.getNonce(address(bare));

        _expectExecuteRevert(
            bare,
            fuse,
            abi.encodeWithSelector(
                HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseTokenMismatch.selector,
                HYPE_INDEX,
                otherAsset
            )
        );

        assertEq(vm.load(address(bare), ADAPTER_SLOT), bytes32(0));
        assertEq(predicted.code.length, 0);
        assertEq(vm.getNonce(address(bare)), nonceBefore);
    }

    // ------------------------------------------------------------------
    // token index guard of the adapter
    // ------------------------------------------------------------------

    function testEnterWithTokenIndexZeroRevertsWithTheAdapterErrorAndStoresNothing() public {
        // a create fuse deployed with the USDC index and a matching grant: the adapter constructor refuses it
        PlasmaVault bare = _deployVaultWithoutGrant();
        _grantOn(bare, 0, address(whype));
        HyperCoreHypeBridgeCreateFuse fuse = _addCreateFuse(bare, address(whype), 0);
        address predicted = vm.computeCreateAddress(address(bare), vm.getNonce(address(bare)));
        uint256 nonceBefore = vm.getNonce(address(bare));

        _expectExecuteRevert(
            bare,
            fuse,
            abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterInvalidTokenIndex.selector,
                uint64(0)
            )
        );

        assertEq(vm.load(address(bare), ADAPTER_SLOT), bytes32(0), "nothing is stored");
        assertEq(predicted.code.length, 0, "no adapter exists");
        assertEq(vm.getNonce(address(bare)), nonceBefore, "the vault nonce did not move");
    }

    function testEnterWithAnyOtherTokenIndexStillCreatesTheAdapter() public {
        // the guard is exactly index 0: the same fixture with index 1 creates the adapter
        _grant(1, address(whype));
        HyperCoreHypeBridgeCreateFuse fuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, address(whype), 1);
        address[] memory fuses = new address[](1);
        fuses[0] = address(fuse);
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        address predicted = vm.computeCreateAddress(address(vault), vm.getNonce(address(vault)));

        _executeEnter(address(fuse));

        assertEq(vm.load(address(vault), ADAPTER_SLOT), bytes32(uint256(uint160(predicted))));
        assertEq(HyperCoreHypeBridgeAdapter(payable(predicted)).HYPE_TOKEN_INDEX(), 1);
    }

    // ------------------------------------------------------------------
    // access
    // ------------------------------------------------------------------

    function testDirectCallOnFuseRevertsAndCreatesNothing() public {
        // The fuse has no storage grants of its own, so the direct call stops at the grant check.
        address predicted = vm.computeCreateAddress(address(createFuse), vm.getNonce(address(createFuse)));

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHypeBridgeCreateFuse.HyperCoreHypeBridgeCreateFuseUnsupportedToken.selector,
                HYPE_INDEX
            )
        );
        createFuse.enter();

        assertEq(predicted.code.length, 0);
        assertEq(vm.load(address(createFuse), ADAPTER_SLOT), bytes32(0));
    }

    function testCallerWithoutRoleCannotReachFuseThroughVault() public {
        address stranger = makeAddr("STRANGER");
        FuseAction[] memory actions = _actions(address(createFuse));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", stranger));
        vault.execute(actions);

        assertEq(vm.load(address(vault), ADAPTER_SLOT), bytes32(0));
    }

    function testEntryContractRefusesFuseAndFuseDoesNotAnswerMarkerCall() public {
        HyperCorePendingSafeExecutor entry = new HyperCorePendingSafeExecutor();

        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                0,
                address(createFuse),
                HyperCoreHypeBridgeCreateFuse.enter.selector
            )
        );
        entry.execute(address(vault), _actions(address(createFuse)));

        (bool ok, bytes memory ret) = address(createFuse).staticcall(
            abi.encodeWithSignature("isHyperCorePendingSafe(bytes4)", HyperCoreHypeBridgeCreateFuse.enter.selector)
        );
        assertFalse(ok);
        assertEq(ret.length, 0);
        assertEq(vm.load(address(vault), ADAPTER_SLOT), bytes32(0));
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------

    function _actions(address fuse_) private pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, abi.encodeWithSelector(HyperCoreHypeBridgeCreateFuse.enter.selector));
    }

    function _create() private {
        _executeEnter(address(createFuse));
    }

    function _executeEnter(address fuse_) private {
        vm.prank(TestAddresses.ALPHA);
        vault.execute(_actions(fuse_));
    }

    function _bridgeAdapter() private view returns (address) {
        ReadResult memory result = vault.read(
            address(bridgeFuse),
            abi.encodeWithSelector(HyperCoreHypeBridgeFuse.getAdapter.selector)
        );
        return abi.decode(result.data, (address));
    }

    function _grant(uint64 tokenIndex_, address evmAsset_) private {
        _grantOn(vault, tokenIndex_, evmAsset_);
    }

    function _grantOn(PlasmaVault vault_, uint64 tokenIndex_, address evmAsset_) private {
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(tokenIndex_, evmAsset_);
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault_, MARKET_ID, NavJumpFloorFixture.withFloor(substrates));
    }

    /// @dev A second vault of the same kind with the market wired but no `SpotToken` grant yet.
    function _deployVaultWithoutGrant() private returns (PlasmaVault deployed) {
        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (deployed, withdrawManager, , ) = HyperCoreTestHelper.deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        IporFusionAccessManager accessManager = PlasmaVaultHelper.accessManagerOf(deployed);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            deployed,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(deployed)))
        );
        vm.stopPrank();
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(deployed)).setPriceOracleMiddleware(address(oracle));
    }

    function _addCreateFuse(
        PlasmaVault vault_,
        address whype_,
        uint64 tokenIndex_
    ) private returns (HyperCoreHypeBridgeCreateFuse fuse) {
        fuse = new HyperCoreHypeBridgeCreateFuse(MARKET_ID, whype_, tokenIndex_);
        address[] memory fuses = new address[](1);
        fuses[0] = address(fuse);
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addFusesToVault(vault_, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault_, MARKET_ID, address(new HyperCoreBalanceFuse(MARKET_ID)));
        vm.stopPrank();
    }

    function _expectExecuteRevert(PlasmaVault vault_, HyperCoreHypeBridgeCreateFuse fuse_, bytes memory data_) private {
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(data_);
        vault_.execute(_actions(address(fuse_)));
    }

    function _countCreatedEvents(Vm.Log[] memory logs_) private pure returns (uint256 count) {
        bytes32 topic = HyperCoreHypeBridgeCreateFuseAdapterCreated.selector;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].topics.length > 0 && logs_[i].topics[0] == topic) ++count;
        }
    }
}
